package proxy

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/subtle"
	"encoding/binary"
	"fmt"
	"hash"
	"io"
	"net"
	"sync"
)

const (
	tlsContentChangeCipherSpec byte = 0x14
	tlsContentAlert            byte = 0x15
	tlsContentHandshake        byte = 0x16
	tlsContentAppData          byte = 0x17

	tlsHSClientHello       byte = 0x01
	tlsHSServerHello       byte = 0x02
	tlsHSServerHelloDone   byte = 0x0e
	tlsHSClientKeyExchange byte = 0x10
	tlsHSFinished          byte = 0x14

	tlsMaxPlaintext = 16384

	cipherPSKAES256CBCSSH384 tlsPSKSuite = 0x00af
	cipherPSKAES128CBCSHA    tlsPSKSuite = 0x008c
)

type tlsPSKSuite uint16

func (s tlsPSKSuite) encKeyLen() int {
	if s == cipherPSKAES256CBCSSH384 {
		return 32
	}
	return 16
}

func (s tlsPSKSuite) macKeyLen() int {
	if s == cipherPSKAES256CBCSSH384 {
		return 48
	}
	return 20
}

func (s tlsPSKSuite) prfHash() func() hash.Hash {
	if s == cipherPSKAES256CBCSSH384 {
		return sha512.New384
	}
	return sha256.New
}

func (s tlsPSKSuite) macHash() func() hash.Hash {
	if s == cipherPSKAES256CBCSSH384 {
		return sha512.New384
	}
	return sha1.New
}

type tlsKeyBlock struct {
	suite          tlsPSKSuite
	clientMACKey   []byte
	serverMACKey   []byte
	clientWriteKey []byte
	serverWriteKey []byte
}

func (k *tlsKeyBlock) zeroize() {
	clear(k.clientMACKey)
	clear(k.serverMACKey)
	clear(k.clientWriteKey)
	clear(k.serverWriteKey)
}

func tlsPRF(secret, label, seed []byte, outLen int, suite tlsPSKSuite) []byte {
	hashFn := suite.prfHash()
	labelSeed := make([]byte, len(label)+len(seed))
	copy(labelSeed, label)
	copy(labelSeed[len(label):], seed)

	hmacCalc := func(data []byte) []byte {
		m := hmac.New(hashFn, secret)
		m.Write(data)
		return m.Sum(nil)
	}

	a := hmacCalc(labelSeed)
	out := make([]byte, 0, outLen+64)
	for len(out) < outLen {
		in := make([]byte, len(a)+len(labelSeed))
		copy(in, a)
		copy(in[len(a):], labelSeed)
		out = append(out, hmacCalc(in)...)
		a = hmacCalc(a)
	}
	return out[:outLen]
}

func pskPremasterSecret(psk []byte) []byte {
	n := len(psk)
	pm := make([]byte, 4+2*n)
	binary.BigEndian.PutUint16(pm[0:2], uint16(n))
	binary.BigEndian.PutUint16(pm[2+n:4+n], uint16(n))
	copy(pm[4+n:], psk)
	return pm
}

func deriveMasterSecret(psk, clientRandom, serverRandom []byte, suite tlsPSKSuite) []byte {
	pm := pskPremasterSecret(psk)
	defer clear(pm)
	seed := make([]byte, 64)
	copy(seed[:32], clientRandom)
	copy(seed[32:], serverRandom)
	return tlsPRF(pm, []byte("master secret"), seed, 48, suite)
}

func deriveKeyBlock(master, clientRandom, serverRandom []byte, suite tlsPSKSuite) tlsKeyBlock {
	seed := make([]byte, 64)
	copy(seed[:32], serverRandom)
	copy(seed[32:], clientRandom)
	macLen := suite.macKeyLen()
	keyLen := suite.encKeyLen()
	kb := tlsPRF(master, []byte("key expansion"), seed, 2*macLen+2*keyLen, suite)
	pos := 0
	clientMAC := bytes.Clone(kb[pos : pos+macLen])
	pos += macLen
	serverMAC := bytes.Clone(kb[pos : pos+macLen])
	pos += macLen
	clientKey := bytes.Clone(kb[pos : pos+keyLen])
	pos += keyLen
	serverKey := bytes.Clone(kb[pos : pos+keyLen])
	clear(kb)
	return tlsKeyBlock{
		suite:          suite,
		clientMACKey:   clientMAC,
		serverMACKey:   serverMAC,
		clientWriteKey: clientKey,
		serverWriteKey: serverKey,
	}
}

func computeRecordMAC(macKey []byte, seq uint64, ct byte, plaintext []byte, suite tlsPSKSuite) []byte {
	var hdr [13]byte
	binary.BigEndian.PutUint64(hdr[0:8], seq)
	hdr[8] = ct
	hdr[9] = 0x03
	hdr[10] = 0x03
	binary.BigEndian.PutUint16(hdr[11:13], uint16(len(plaintext)))
	m := hmac.New(suite.macHash(), macKey)
	m.Write(hdr[:])
	m.Write(plaintext)
	return m.Sum(nil)
}

func encryptTLSRecord(encKey, macKey []byte, seq uint64, ct byte, plaintext []byte, suite tlsPSKSuite) ([]byte, error) {
	mac := computeRecordMAC(macKey, seq, ct, plaintext, suite)
	padLen := 16 - ((len(plaintext) + len(mac)) % 16)
	buf := make([]byte, len(plaintext)+len(mac)+padLen)
	copy(buf, plaintext)
	copy(buf[len(plaintext):], mac)
	for i := len(plaintext) + len(mac); i < len(buf); i++ {
		buf[i] = byte(padLen - 1)
	}
	iv := make([]byte, 16)
	if _, err := io.ReadFull(rand.Reader, iv); err != nil {
		return nil, err
	}
	blk, err := aes.NewCipher(encKey)
	if err != nil {
		return nil, err
	}
	ciphertext := make([]byte, len(buf))
	cipher.NewCBCEncrypter(blk, iv).CryptBlocks(ciphertext, buf)
	clear(buf)
	out := make([]byte, 16+len(ciphertext))
	copy(out[:16], iv)
	copy(out[16:], ciphertext)
	return out, nil
}

func decryptTLSRecord(decKey, macKey []byte, seq uint64, ct byte, encrypted []byte, suite tlsPSKSuite) ([]byte, error) {
	if len(encrypted) < 32 || (len(encrypted)-16)%16 != 0 {
		return nil, ErrProtocol
	}
	iv := encrypted[:16]
	ciphertext := encrypted[16:]
	blk, err := aes.NewCipher(decKey)
	if err != nil {
		return nil, err
	}
	plain := make([]byte, len(ciphertext))
	cipher.NewCBCDecrypter(blk, iv).CryptBlocks(plain, ciphertext)
	padVal := int(plain[len(plain)-1])
	padLen := padVal + 1
	macLen := suite.macKeyLen()
	if padLen > len(plain) || len(plain)-padLen < macLen {
		clear(plain)
		return nil, ErrProtocol
	}
	for i := len(plain) - padLen; i < len(plain); i++ {
		if int(plain[i]) != padVal {
			clear(plain)
			return nil, ErrProtocol
		}
	}
	contentLen := len(plain) - padLen - macLen
	msg := bytes.Clone(plain[:contentLen])
	gotMAC := plain[contentLen : contentLen+macLen]
	expectedMAC := computeRecordMAC(macKey, seq, ct, msg, suite)
	ok := subtle.ConstantTimeCompare(gotMAC, expectedMAC) == 1
	clear(plain)
	if !ok {
		clear(msg)
		return nil, ErrProtocol
	}
	return msg, nil
}

func finishedVerifyData(master, label, transcript []byte, suite tlsPSKSuite) []byte {
	h := suite.prfHash()()
	h.Write(transcript)
	return tlsPRF(master, label, h.Sum(nil), 12, suite)
}

func makeTLSRecord(ct byte, payload []byte) []byte {
	out := make([]byte, 5+len(payload))
	out[0] = ct
	out[1] = 0x03
	out[2] = 0x03
	binary.BigEndian.PutUint16(out[3:5], uint16(len(payload)))
	copy(out[5:], payload)
	return out
}

func makeTLSHandshake(msgType byte, body []byte) []byte {
	out := make([]byte, 4+len(body))
	out[0] = msgType
	n := len(body)
	out[1] = byte(n >> 16)
	out[2] = byte(n >> 8)
	out[3] = byte(n)
	copy(out[4:], body)
	return out
}

func readTLSRecord(r io.Reader) (byte, []byte, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	length := int(binary.BigEndian.Uint16(hdr[3:5]))
	if length > 18432 {
		return 0, nil, ErrProtocol
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(r, payload); err != nil {
		return 0, nil, err
	}
	return hdr[0], payload, nil
}

func parseTLSHandshakeMessages(data []byte) ([][2][]byte, error) {
	var msgs [][2][]byte
	pos := 0
	for pos < len(data) {
		if pos+4 > len(data) {
			return nil, ErrProtocol
		}
		msgType := data[pos]
		msgLen := int(data[pos+1])<<16 | int(data[pos+2])<<8 | int(data[pos+3])
		if pos+4+msgLen > len(data) {
			return nil, ErrProtocol
		}
		msgs = append(msgs, [2][]byte{{msgType}, data[pos+4 : pos+4+msgLen]})
		pos += 4 + msgLen
	}
	return msgs, nil
}

type TLSPSKConn struct {
	conn     net.Conn
	keys     tlsKeyBlock
	readMu   sync.Mutex
	writeMu  sync.Mutex
	readSeq  uint64
	writeSeq uint64
	readBuf  []byte
}

func DialTLSPSK(conn net.Conn, psk []byte) (*TLSPSKConn, error) {
	if len(psk) == 0 {
		return nil, ErrProtocol
	}
	clientRandom := make([]byte, 32)
	if _, err := io.ReadFull(rand.Reader, clientRandom); err != nil {
		return nil, err
	}
	var chBody bytes.Buffer
	chBody.Write([]byte{0x03, 0x03})
	chBody.Write(clientRandom)
	chBody.WriteByte(0x00)
	chBody.Write([]byte{0x00, 0x04})
	chBody.Write([]byte{0x00, 0xaf, 0x00, 0x8c})
	chBody.Write([]byte{0x01, 0x00})

	ch := makeTLSHandshake(tlsHSClientHello, chBody.Bytes())
	transcript := append([]byte(nil), ch...)
	if _, err := conn.Write(makeTLSRecord(tlsContentHandshake, ch)); err != nil {
		return nil, err
	}

	var serverRandom [32]byte
	var selectedCipher uint16
	gotServerHello := false
	gotHelloDone := false
	for !gotHelloDone {
		ct, payload, err := readTLSRecord(conn)
		if err != nil {
			return nil, err
		}
		if ct == tlsContentAlert {
			return nil, fmt.Errorf("tls alert")
		}
		if ct != tlsContentHandshake {
			return nil, ErrProtocol
		}
		transcript = append(transcript, payload...)
		msgs, err := parseTLSHandshakeMessages(payload)
		if err != nil {
			return nil, err
		}
		for _, msg := range msgs {
			switch msg[0][0] {
			case tlsHSServerHello:
				body := msg[1]
				if len(body) < 35 {
					return nil, ErrProtocol
				}
				copy(serverRandom[:], body[2:34])
				sidLen := int(body[34])
				if len(body) < 35+sidLen+2 {
					return nil, ErrProtocol
				}
				selectedCipher = binary.BigEndian.Uint16(body[35+sidLen : 37+sidLen])
				gotServerHello = true
			case tlsHSServerHelloDone:
				gotHelloDone = true
			}
		}
	}
	if !gotServerHello {
		return nil, ErrProtocol
	}
	suite := tlsPSKSuite(selectedCipher)
	if suite != cipherPSKAES256CBCSSH384 && suite != cipherPSKAES128CBCSHA {
		return nil, ErrProtocol
	}
	master := deriveMasterSecret(psk, clientRandom, serverRandom[:], suite)
	defer clear(master)
	keys := deriveKeyBlock(master, clientRandom, serverRandom[:], suite)

	cke := makeTLSHandshake(tlsHSClientKeyExchange, []byte{0x00, 0x00})
	transcript = append(transcript, cke...)
	if _, err := conn.Write(makeTLSRecord(tlsContentHandshake, cke)); err != nil {
		keys.zeroize()
		return nil, err
	}
	if _, err := conn.Write(makeTLSRecord(tlsContentChangeCipherSpec, []byte{0x01})); err != nil {
		keys.zeroize()
		return nil, err
	}

	clientVD := finishedVerifyData(master, []byte("client finished"), transcript, suite)
	fin := makeTLSHandshake(tlsHSFinished, clientVD)
	transcript = append(transcript, fin...)
	encFin, err := encryptTLSRecord(keys.clientWriteKey, keys.clientMACKey, 0, tlsContentHandshake, fin, suite)
	if err != nil {
		keys.zeroize()
		return nil, err
	}
	if _, err := conn.Write(makeTLSRecord(tlsContentHandshake, encFin)); err != nil {
		keys.zeroize()
		return nil, err
	}

	var serverSeq uint64
	gotCCS := false
	for {
		ct, payload, err := readTLSRecord(conn)
		if err != nil {
			keys.zeroize()
			return nil, err
		}
		if ct == tlsContentAlert {
			keys.zeroize()
			return nil, fmt.Errorf("tls alert")
		}
		if ct == tlsContentChangeCipherSpec {
			gotCCS = true
			continue
		}
		if !gotCCS || (ct != tlsContentHandshake && ct != tlsContentAppData) {
			keys.zeroize()
			return nil, ErrProtocol
		}
		plain, err := decryptTLSRecord(keys.serverWriteKey, keys.serverMACKey, serverSeq, tlsContentHandshake, payload, suite)
		if err != nil {
			keys.zeroize()
			return nil, err
		}
		serverSeq++
		if len(plain) < 16 || plain[0] != tlsHSFinished {
			keys.zeroize()
			return nil, ErrProtocol
		}
		expectedServerVD := finishedVerifyData(master, []byte("server finished"), transcript, suite)
		if subtle.ConstantTimeCompare(plain[4:16], expectedServerVD) != 1 {
			keys.zeroize()
			return nil, ErrProtocol
		}
		break
	}

	return &TLSPSKConn{
		conn:     conn,
		keys:     keys,
		writeSeq: 1,
		readSeq:  serverSeq,
	}, nil
}

func (c *TLSPSKConn) WriteAppData(data []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	for len(data) > 0 {
		n := len(data)
		if n > tlsMaxPlaintext {
			n = tlsMaxPlaintext
		}
		enc, err := encryptTLSRecord(c.keys.clientWriteKey, c.keys.clientMACKey, c.writeSeq, tlsContentAppData, data[:n], c.keys.suite)
		if err != nil {
			return err
		}
		c.writeSeq++
		if _, err := c.conn.Write(makeTLSRecord(tlsContentAppData, enc)); err != nil {
			return err
		}
		data = data[n:]
	}
	return nil
}

func (c *TLSPSKConn) ReadAppData() ([]byte, error) {
	c.readMu.Lock()
	defer c.readMu.Unlock()
	return c.readAppDataLocked()
}

func (c *TLSPSKConn) readAppDataLocked() ([]byte, error) {
	for {
		ct, payload, err := readTLSRecord(c.conn)
		if err != nil {
			return nil, err
		}
		if ct == tlsContentAlert {
			return nil, io.EOF
		}
		if ct != tlsContentAppData {
			return nil, ErrProtocol
		}
		plain, err := decryptTLSRecord(c.keys.serverWriteKey, c.keys.serverMACKey, c.readSeq, tlsContentAppData, payload, c.keys.suite)
		if err != nil {
			return nil, err
		}
		c.readSeq++
		if len(plain) == 0 {
			continue
		}
		return plain, nil
	}
}

func (c *TLSPSKConn) ReadIPv6Packet() ([]byte, error) {
	c.readMu.Lock()
	defer c.readMu.Unlock()
	for {
		if len(c.readBuf) >= 40 {
			if c.readBuf[0]>>4 != 6 {
				return nil, ErrProtocol
			}
			total := 40 + int(binary.BigEndian.Uint16(c.readBuf[4:6]))
			if total > MaxFrameSize {
				return nil, ErrProtocol
			}
			if len(c.readBuf) >= total {
				pkt := bytes.Clone(c.readBuf[:total])
				c.readBuf = append(c.readBuf[:0], c.readBuf[total:]...)
				return pkt, nil
			}
		}
		chunk, err := c.readAppDataLocked()
		if err != nil {
			return nil, err
		}
		c.readBuf = append(c.readBuf, chunk...)
	}
}

func (c *TLSPSKConn) WriteIPv6Packet(pkt []byte) error {
	if !ValidIPv6Packet(pkt) {
		return ErrProtocol
	}
	return c.WriteAppData(pkt)
}

func (c *TLSPSKConn) Close() error {
	if c == nil {
		return nil
	}
	err := c.conn.Close()
	c.readMu.Lock()
	defer c.readMu.Unlock()
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	c.keys.zeroize()
	return err
}

func ValidIPv6Packet(pkt []byte) bool {
	if len(pkt) < MinIPv6Size || len(pkt) > MaxFrameSize {
		return false
	}
	if pkt[0]>>4 != 6 {
		return false
	}
	total := 40 + int(binary.BigEndian.Uint16(pkt[4:6]))
	return total == len(pkt)
}
