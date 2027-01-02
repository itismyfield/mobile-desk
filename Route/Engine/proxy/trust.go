package proxy

import (
	"bytes"
	"crypto/ed25519"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/xml"
	"errors"
	"io"
	"strings"
)

var ErrInvalidTrust = errors.New("invalid trust record")

type Trust struct {
	HostID         string
	HostPrivateKey ed25519.PrivateKey
	HostPublicKey  ed25519.PublicKey
	PeerID         []byte
	PeerPublicKey  ed25519.PublicKey
}

func (t *Trust) Zeroize() {
	if t == nil {
		return
	}
	clear(t.HostPrivateKey)
	clear(t.HostPublicKey)
	clear(t.PeerID)
	clear(t.PeerPublicKey)
	t.HostID = ""
}

func (t *Trust) Clone() *Trust {
	if t == nil {
		return nil
	}
	return &Trust{
		HostID:         t.HostID,
		HostPrivateKey: ed25519.PrivateKey(bytes.Clone(t.HostPrivateKey)),
		HostPublicKey:  ed25519.PublicKey(bytes.Clone(t.HostPublicKey)),
		PeerID:         bytes.Clone(t.PeerID),
		PeerPublicKey:  ed25519.PublicKey(bytes.Clone(t.PeerPublicKey)),
	}
}

func (t *Trust) Equal(other *Trust) bool {
	if t == nil || other == nil {
		return t == other
	}
	return t.HostID == other.HostID &&
		subtle.ConstantTimeCompare(t.HostPrivateKey, other.HostPrivateKey) == 1 &&
		bytes.Equal(t.HostPublicKey, other.HostPublicKey) &&
		bytes.Equal(t.PeerID, other.PeerID) &&
		bytes.Equal(t.PeerPublicKey, other.PeerPublicKey)
}

func ParseTrust(raw []byte) (*Trust, error) {
	if len(raw) < 36 || len(raw) > 65535 || raw[0] != 1 {
		return nil, ErrInvalidTrust
	}
	plistLen := int(binary.BigEndian.Uint16(raw[1:3]))
	if 3+plistLen+32 >= len(raw) {
		return nil, ErrInvalidTrust
	}
	plistBytes := raw[3 : 3+plistLen]
	peerKey := bytes.Clone(raw[3+plistLen : 3+plistLen+32])
	peerID := bytes.Clone(raw[3+plistLen+32:])
	if len(peerID) == 0 || isAllZero(peerKey) {
		return nil, ErrInvalidTrust
	}
	fields, err := parseFlatPlistDict(plistBytes)
	if err != nil {
		return nil, ErrInvalidTrust
	}
	hostID := fields["identifier"]
	if len(hostID) == 0 || len(hostID) > 255 {
		return nil, ErrInvalidTrust
	}
	pubBytes, err := decodePlistBase64(fields["public_key"])
	if err != nil || len(pubBytes) != ed25519.PublicKeySize {
		return nil, ErrInvalidTrust
	}
	privSeed, err := decodePlistBase64(fields["private_key"])
	if err != nil || len(privSeed) != ed25519.SeedSize {
		return nil, ErrInvalidTrust
	}
	if altIRKRaw, ok := fields["alt_irk"]; ok {
		altIRK, err := decodePlistBase64(altIRKRaw)
		if err != nil || len(altIRK) != 16 {
			return nil, ErrInvalidTrust
		}
	}
	privKey := ed25519.NewKeyFromSeed(privSeed)
	clear(privSeed)
	derivedPub := privKey.Public().(ed25519.PublicKey)
	if !bytes.Equal(derivedPub, pubBytes) {
		clear(privKey)
		return nil, ErrInvalidTrust
	}
	return &Trust{
		HostID:         hostID,
		HostPrivateKey: privKey,
		HostPublicKey:  ed25519.PublicKey(pubBytes),
		PeerID:         peerID,
		PeerPublicKey:  ed25519.PublicKey(peerKey),
	}, nil
}

func isAllZero(b []byte) bool {
	var acc byte
	for _, v := range b {
		acc |= v
	}
	return acc == 0
}

func decodePlistBase64(raw string) ([]byte, error) {
	cleaned := strings.Map(func(r rune) rune {
		switch r {
		case ' ', '\t', '\r', '\n':
			return -1
		default:
			return r
		}
	}, raw)
	if cleaned == "" {
		return nil, ErrInvalidTrust
	}
	return base64.StdEncoding.DecodeString(cleaned)
}

func parseFlatPlistDict(data []byte) (map[string]string, error) {
	dec := xml.NewDecoder(bytes.NewReader(data))
	out := make(map[string]string)
	inDict := false
	dictDepth := 0
	currentKey := ""
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		switch t := tok.(type) {
		case xml.StartElement:
			switch t.Name.Local {
			case "dict":
				dictDepth++
				if dictDepth == 1 {
					inDict = true
				}
			case "key":
				if inDict && dictDepth == 1 {
					var k string
					if err := dec.DecodeElement(&k, &t); err != nil {
						return nil, err
					}
					currentKey = k
				}
			case "string", "data":
				if inDict && dictDepth == 1 && currentKey != "" {
					var v string
					if err := dec.DecodeElement(&v, &t); err != nil {
						return nil, err
					}
					out[currentKey] = v
					currentKey = ""
				}
			}
		case xml.EndElement:
			if t.Name.Local == "dict" {
				dictDepth--
				if dictDepth == 0 {
					inDict = false
				}
			}
		}
	}
	return out, nil
}
