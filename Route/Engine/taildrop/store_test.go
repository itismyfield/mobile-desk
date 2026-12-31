package taildrop

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"hash"
	"io"
	"io/fs"
	"math/rand/v2"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"testing"
	"time"

	"tailscale.com/feature/taildrop"
)

const suffix = ".nPeer" + upstreamSuffix

func open(t *testing.T, dir string, enabled bool) (*Store, *[]File) {
	t.Helper()
	received := &[]File{}
	names := func(id string) string {
		if id == "nPeer" {
			return "MacBook"
		}
		return "unexpected " + id
	}
	s, err := Open(dir, enabled, names, func(f File) { *received = append(*received, f) })
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s, received
}

func put(s *Store, name string, r io.Reader, offset int64) error {
	w, path, err := s.OpenWriter(name+suffix, offset, 0o666)
	if err != nil {
		return err
	}
	defer w.Close()
	if _, err := io.Copy(w, r); err != nil {
		return err
	}
	if err := w.Close(); err != nil {
		return err
	}
	_, err = s.Rename(path, name)
	return err
}

type generated struct {
	left    int64
	source  *rand.ChaCha8
	sum     hash.Hash
	largest int
	peak    uint64
	reads   int
}

func (g *generated) Read(p []byte) (int, error) {
	if g.left == 0 {
		return 0, io.EOF
	}
	g.largest = max(g.largest, len(p))
	if g.reads++; g.reads%512 == 0 {
		var stats runtime.MemStats
		runtime.ReadMemStats(&stats)
		g.peak = max(g.peak, stats.HeapAlloc)
	}
	p = p[:min(int64(len(p)), g.left)]
	g.source.Read(p)
	g.sum.Write(p)
	g.left -= int64(len(p))
	return len(p), nil
}

func TestLargeTransferStreams(t *testing.T) {
	s, received := open(t, t.TempDir(), true)
	const size = 256 << 20
	runtime.GC()
	var before runtime.MemStats
	runtime.ReadMemStats(&before)
	source := &generated{left: size, source: rand.NewChaCha8([32]byte{1}), sum: sha256.New()}
	if err := put(s, "movie.mov", source, 0); err != nil {
		t.Fatal(err)
	}
	if source.largest > 32<<10 {
		t.Fatal("copy buffer ", source.largest)
	}
	if growth := int64(source.peak) - int64(before.HeapAlloc); growth > 8<<20 {
		t.Fatal("heap grew by ", growth)
	}
	file, err := os.Open((*received)[0].Path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	sum := sha256.New()
	if n, err := io.Copy(sum, file); err != nil || n != size || !bytes.Equal(sum.Sum(nil), source.sum.Sum(nil)) {
		t.Fatal("stored file differs ", n, err)
	}
}

func TestUnsafeNamesRejected(t *testing.T) {
	dir := t.TempDir()
	s, received := open(t, filepath.Join(dir, "root"), true)
	for _, name := range []string{"", ".", "..", "...", "../a", "a/../../b", "/etc/passwd", "a/b", `a\b`, `..\a`, "a\x00b", "a\nb", " a", "a ", "\xff"} {
		if err := put(s, name, bytes.NewReader([]byte("x")), 0); !errors.Is(err, taildrop.ErrInvalidFileName) {
			t.Errorf("put(%q) = %v", name, err)
		}
		if _, err := s.Rename("a"+partSuffix, name); !errors.Is(err, taildrop.ErrInvalidFileName) {
			t.Errorf("Rename(%q) = %v", name, err)
		}
		if _, err := s.OpenReader("../" + name + suffix); !errors.Is(err, taildrop.ErrInvalidFileName) {
			t.Errorf("OpenReader(%q) = %v", name, err)
		}
	}
	if len(*received) != 0 {
		t.Fatal("received ", *received)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		t.Fatal("escaped the root ", entries, err)
	}
}

func TestCollisionsAreNumbered(t *testing.T) {
	s, received := open(t, t.TempDir(), true)
	for _, name := range []string{"photo.jpg", "photo.jpg", "photo.jpg", "README", "README", ".env", ".env", "사진.heic", "사진.heic", "tool.exe"} {
		if err := put(s, name, bytes.NewReader([]byte(name)), 0); err != nil {
			t.Fatal(name, err)
		}
	}
	want := []string{"photo.jpg", "photo (1).jpg", "photo (2).jpg", "README", "README (1)", ".env", ".env (1)", "사진.heic", "사진 (1).heic", "tool.exe"}
	for i, file := range *received {
		if file.Name != want[i] || file.Sender != "MacBook" || filepath.Base(file.Path) != want[i] {
			t.Errorf("file %d = %+v", i, file)
		}
	}
}

func TestInterruptedTransferResumes(t *testing.T) {
	dir := t.TempDir()
	s, received := open(t, dir, true)
	payload := bytes.Repeat([]byte("0123456789abcdef"), 16<<10)
	broken := io.MultiReader(bytes.NewReader(payload[:100_000]), failingReader{})
	if err := put(s, "photo.jpg", broken, 0); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, partialDir, "photo.jpg.nPeer.part")); err != nil {
		t.Fatal(err)
	}
	status, err := s.Status()
	if err != nil || len(status.Files) != 0 || status.Receiving != 0 || len(*received) != 0 {
		t.Fatalf("partial file published %+v %v", status, err)
	}
	if names, err := s.ListFiles(); err != nil || !slices.Equal(names, []string{"photo.jpg" + suffix}) {
		t.Fatal(names, err)
	}
	if err := put(s, "photo.jpg", bytes.NewReader(nil), 100_001); err == nil {
		t.Fatal("resumed past the end")
	}
	if err := put(s, "photo.jpg", bytes.NewReader(payload[64<<10:]), 64<<10); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile((*received)[0].Path); err != nil || !bytes.Equal(data, payload) {
		t.Fatal("resumed file differs ", err)
	}
	if names, _ := s.ListFiles(); len(names) != 0 {
		t.Fatal("partial file remains ", names)
	}
}

func TestRestartedTransferDropsOldTail(t *testing.T) {
	s, received := open(t, t.TempDir(), true)
	if err := put(s, "a.txt", io.MultiReader(bytes.NewReader([]byte("long old content")), failingReader{}), 0); err == nil {
		t.Fatal("interrupted transfer succeeded")
	}
	if err := put(s, "a.txt", bytes.NewReader([]byte("new")), 0); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile((*received)[0].Path); err != nil || string(data) != "new" {
		t.Fatalf("%q %v", data, err)
	}
}

func TestStalePartialsRemoved(t *testing.T) {
	dir := t.TempDir()
	s, _ := open(t, dir, true)
	for _, name := range []string{"old", "recent"} {
		if err := put(s, name, failingReader{}, 0); err == nil {
			t.Fatal("interrupted transfer succeeded")
		}
	}
	past := time.Now().Add(-2 * staleAfter)
	if err := os.Chtimes(filepath.Join(dir, partialDir, "old.nPeer.part"), past, past); err != nil {
		t.Fatal(err)
	}
	s.Close()
	s, _ = open(t, dir, true)
	if names, err := s.ListFiles(); err != nil || !slices.Equal(names, []string{"recent" + suffix}) {
		t.Fatal(names, err)
	}
	w, _, err := s.OpenWriter("recent"+suffix, 0, 0o666)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Remove("recent" + suffix); !errors.Is(err, errBusy) {
		t.Fatal("removed an active transfer ", err)
	}
	if _, _, err := s.OpenWriter("recent"+suffix, 0, 0o666); !errors.Is(err, taildrop.ErrFileExists) {
		t.Fatal("opened an active transfer twice ", err)
	}
	w.Close()
	if err := s.Remove("recent" + suffix); err != nil {
		t.Fatal(err)
	}
	if err := s.Remove("recent" + suffix); !errors.Is(err, fs.ErrNotExist) {
		t.Fatal(err)
	}
}

func TestDisabledRejects(t *testing.T) {
	s, received := open(t, t.TempDir(), false)
	if err := put(s, "a.txt", bytes.NewReader([]byte("a")), 0); !errors.Is(err, taildrop.ErrNoTaildrop) {
		t.Fatal(err)
	}
	if _, err := s.OpenReader("a.txt" + suffix); !errors.Is(err, taildrop.ErrNoTaildrop) {
		t.Fatal(err)
	}
	s.SetEnabled(true)
	w, _, err := s.OpenWriter("b.txt"+suffix, 0, 0o666)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte("b")); err != nil {
		t.Fatal(err)
	}
	s.SetEnabled(false)
	if _, err := w.Write([]byte("b")); !errors.Is(err, taildrop.ErrNoTaildrop) {
		t.Fatal(err)
	}
	w.Close()
	if len(*received) != 0 {
		t.Fatal("received ", *received)
	}
}

func TestStatusAndClear(t *testing.T) {
	dir := t.TempDir()
	s, received := open(t, dir, true)
	for _, name := range []string{"a.txt", "b.txt", "c.txt"} {
		if err := put(s, name, bytes.NewReader([]byte(name)), 0); err != nil {
			t.Fatal(err)
		}
	}
	first, second := (*received)[0], (*received)[1]
	if err := s.Clear(first.ID); err != nil {
		t.Fatal(err)
	}
	if err := s.Clear(first.ID); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(second.Path); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, filesDir, "unlisted.txt"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	s.Close()
	s, _ = open(t, dir, true)
	status, err := s.Status()
	if err != nil || len(status.Files) != 2 {
		t.Fatalf("%+v %v", status, err)
	}
	again, err := s.Status()
	if err != nil || !slices.Equal(again.Files, status.Files) {
		t.Fatalf("unstable listing %+v %v", again, err)
	}
	for _, file := range status.Files {
		switch file.Name {
		case "c.txt":
			if file != (*received)[2] {
				t.Errorf("reloaded %+v", file)
			}
		case "unlisted.txt":
			if file.ID == "" || file.Size != 1 {
				t.Errorf("recovered %+v", file)
			}
		default:
			t.Error("unexpected ", file.Name)
		}
	}
}

type failingReader struct{}

func (failingReader) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }

func TestDisabledRejectsListAndRename(t *testing.T) {
	s, _ := open(t, t.TempDir(), true)
	w, path, err := s.OpenWriter("note.txt"+suffix, 0, 0o666)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	s.SetEnabled(false)
	if _, err := s.ListFiles(); !errors.Is(err, taildrop.ErrNoTaildrop) {
		t.Fatalf("ListFiles when disabled = %v", err)
	}
	if _, err := s.Rename(path, "note.txt"); !errors.Is(err, taildrop.ErrNoTaildrop) {
		t.Fatalf("Rename when disabled = %v", err)
	}
}

func TestRenameRejectsConcurrentRetryOverwrite(t *testing.T) {
	s, _ := open(t, t.TempDir(), true)
	w1, path, err := s.OpenWriter("doc.txt"+suffix, 0, 0o666)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w1.Write([]byte("complete-payload")); err != nil {
		t.Fatal(err)
	}
	if err := w1.Close(); err != nil {
		t.Fatal(err)
	}
	w2, _, err := s.OpenWriter("doc.txt"+suffix, 0, 0o666)
	if err != nil {
		t.Fatal(err)
	}
	defer w2.Close()
	if _, err := s.Rename(path, "doc.txt"); !errors.Is(err, errBusy) {
		t.Fatalf("Rename during active retry = %v, want errBusy", err)
	}
}
