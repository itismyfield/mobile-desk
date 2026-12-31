package taildrop

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
	"unicode/utf8"

	"tailscale.com/feature/taildrop"
)

const (
	filesDir       = "files"
	partialDir     = "partial"
	indexName      = "index.json"
	indexTemp      = "index.json.tmp"
	partSuffix     = ".part"
	upstreamSuffix = ".partial"
	staleAfter     = time.Hour
)

var errBusy = errors.New("transfer in progress")

type File struct {
	ID         string `json:"id"`
	Name       string `json:"filename"`
	Size       int64  `json:"size"`
	Path       string `json:"path"`
	Sender     string `json:"sender"`
	ReceivedAt int64  `json:"receivedAt"`
}

type Status struct {
	Enabled   bool   `json:"enabled"`
	Receiving int    `json:"receiving"`
	Files     []File `json:"files"`
}

type record struct {
	ID         string `json:"id"`
	Sender     string `json:"sender"`
	ReceivedAt int64  `json:"receivedAt"`
}

type Store struct {
	dir     string
	root    *os.Root
	sender  func(nodeID string) string
	notify  func(File)
	enabled atomic.Bool

	mu         sync.Mutex
	index      map[string]record
	active     map[string]bool
	closedSize map[string]int64
}

var _ taildrop.FileOps = (*Store)(nil)

func Open(dir string, enabled bool, sender func(nodeID string) string, notify func(File)) (*Store, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	s := &Store{
		dir: dir, root: root, sender: sender, notify: notify,
		index: map[string]record{}, active: map[string]bool{}, closedSize: map[string]int64{},
	}
	s.enabled.Store(enabled)
	for _, name := range []string{filesDir, partialDir} {
		if err := root.MkdirAll(name, 0o700); err != nil {
			root.Close()
			return nil, err
		}
	}
	if data, err := root.ReadFile(indexName); err == nil {
		if json.Unmarshal(data, &s.index) != nil || s.index == nil {
			s.index = map[string]record{}
		}
	}
	if err := s.removeStale(time.Now().Add(-staleAfter)); err != nil {
		root.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error { return s.root.Close() }

func (s *Store) Enabled() bool { return s.enabled.Load() }

func (s *Store) SetEnabled(enabled bool) { s.enabled.Store(enabled) }

func (s *Store) removeStale(before time.Time) error {
	entries, err := fs.ReadDir(s.root.FS(), partialDir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if info.ModTime().Before(before) {
			if err := s.root.Remove(filepath.Join(partialDir, entry.Name())); err != nil {
				return err
			}
		}
	}
	return nil
}

func validName(name string) bool {
	if name == "" || strings.Trim(name, ".") == "" || !utf8.ValidString(name) || strings.TrimSpace(name) != name {
		return false
	}
	return !strings.ContainsFunc(name, func(r rune) bool {
		return r == '/' || r == '\\' || unicode.IsControl(r)
	})
}

func partialPath(name string) (string, error) {
	base, ok := strings.CutSuffix(name, upstreamSuffix)
	if !ok || !validName(base) {
		return "", taildrop.ErrInvalidFileName
	}
	return filepath.Join(partialDir, base+partSuffix), nil
}

func numbered(name string, n int) string {
	if n == 0 {
		return name
	}
	ext := filepath.Ext(name)
	stem := strings.TrimSuffix(name, ext)
	if stem == "" {
		stem, ext = name, ""
	}
	return fmt.Sprintf("%s (%d)%s", stem, n, ext)
}

type partialWriter struct {
	store *Store
	file  *os.File
	path  string
	pos   int64
	once  sync.Once
}

func (w *partialWriter) Write(p []byte) (int, error) {
	if !w.store.Enabled() {
		return 0, taildrop.ErrNoTaildrop
	}
	n, err := w.file.Write(p)
	w.pos += int64(n)
	return n, err
}

func (w *partialWriter) Close() (err error) {
	w.once.Do(func() {
		err = w.file.Close()
		w.store.release(w.path, w.pos, err == nil)
	})
	return err
}

func (s *Store) release(path string, written int64, ok bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.active, path)
	if ok {
		s.closedSize[path] = written
	} else {
		delete(s.closedSize, path)
	}
}

func (s *Store) OpenWriter(name string, offset int64, _ os.FileMode) (io.WriteCloser, string, error) {
	if !s.Enabled() {
		return nil, "", taildrop.ErrNoTaildrop
	}
	path, err := partialPath(name)
	if err != nil {
		return nil, "", err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active[path] {
		return nil, "", taildrop.ErrFileExists
	}
	file, err := s.root.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, "", err
	}
	if err := seekPartial(file, offset); err != nil {
		file.Close()
		return nil, "", err
	}
	delete(s.closedSize, path)
	s.active[path] = true
	return &partialWriter{store: s, file: file, path: path, pos: offset}, filepath.Join(s.dir, path), nil
}

func seekPartial(file *os.File, offset int64) error {
	info, err := file.Stat()
	if err != nil {
		return err
	}
	if offset < 0 || offset > info.Size() {
		return fmt.Errorf("offset %d out of range", offset)
	}
	if err := file.Truncate(offset); err != nil {
		return err
	}
	_, err = file.Seek(offset, io.SeekStart)
	return err
}

func (s *Store) OpenReader(name string) (io.ReadCloser, error) {
	if !s.Enabled() {
		return nil, taildrop.ErrNoTaildrop
	}
	path, err := partialPath(name)
	if err != nil {
		return nil, err
	}
	return s.root.Open(path)
}

func (s *Store) Stat(name string) (fs.FileInfo, error) {
	path, err := partialPath(name)
	if err != nil {
		return nil, err
	}
	return s.root.Stat(path)
}

func (s *Store) Remove(name string) error {
	path, err := partialPath(name)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active[path] {
		return errBusy
	}
	delete(s.closedSize, path)
	return s.root.Remove(path)
}

func (s *Store) ListFiles() ([]string, error) {
	if !s.Enabled() {
		return nil, taildrop.ErrNoTaildrop
	}
	entries, err := fs.ReadDir(s.root.FS(), partialDir)
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(entries))
	for _, entry := range entries {
		if base, ok := strings.CutSuffix(entry.Name(), partSuffix); ok {
			names = append(names, base+upstreamSuffix)
		}
	}
	return names, nil
}

func (s *Store) Rename(oldPath, newName string) (string, error) {
	if !s.Enabled() {
		return "", taildrop.ErrNoTaildrop
	}
	if !validName(newName) {
		return "", taildrop.ErrInvalidFileName
	}
	part := filepath.Base(oldPath)
	nodeID := strings.TrimPrefix(strings.TrimSuffix(part, partSuffix), newName+".")
	received := File{ID: rand.Text(), Sender: s.sender(nodeID), ReceivedAt: time.Now().Unix()}
	if err := s.publish(filepath.Join(partialDir, part), newName, &received); err != nil {
		return "", err
	}
	s.notify(received)
	return received.Path, nil
}

func (s *Store) publish(partial, name string, received *File) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.Enabled() {
		return taildrop.ErrNoTaildrop
	}
	if s.active[partial] {
		return errBusy
	}
	expectedSize, hasClosed := s.closedSize[partial]
	info, err := s.root.Stat(partial)
	if err != nil {
		return err
	}
	if hasClosed && info.Size() != expectedSize {
		return errBusy
	}
	delete(s.closedSize, partial)
	target := ""
	for n := 0; ; n++ {
		received.Name = numbered(name, n)
		target = filepath.Join(filesDir, received.Name)
		if _, err = s.root.Lstat(target); errors.Is(err, fs.ErrNotExist) {
			break
		}
		if err != nil {
			return err
		}
	}
	if err := s.root.Rename(partial, target); err != nil {
		return err
	}
	received.Size = info.Size()
	received.Path = filepath.Join(s.dir, target)
	s.index[received.Name] = record{received.ID, received.Sender, received.ReceivedAt}
	_ = s.saveIndexLocked()
	return nil
}

func (s *Store) saveIndexLocked() error {
	data, err := json.Marshal(s.index)
	if err != nil {
		return err
	}
	if err := s.root.WriteFile(indexTemp, data, 0o600); err != nil {
		return err
	}
	return s.root.Rename(indexTemp, indexName)
}

func (s *Store) Status() (Status, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	entries, err := fs.ReadDir(s.root.FS(), filesDir)
	if err != nil {
		return Status{}, err
	}
	status := Status{Enabled: s.Enabled(), Receiving: len(s.active), Files: []File{}}
	index := make(map[string]record, len(entries))
	changed := false
	for _, entry := range entries {
		info, err := entry.Info()
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return Status{}, err
		}
		known, ok := s.index[entry.Name()]
		if !ok {
			known = record{ID: rand.Text(), ReceivedAt: info.ModTime().Unix()}
			changed = true
		}
		index[entry.Name()] = known
		status.Files = append(status.Files, File{
			ID: known.ID, Name: entry.Name(), Size: info.Size(),
			Path:   filepath.Join(s.dir, filesDir, entry.Name()),
			Sender: known.Sender, ReceivedAt: known.ReceivedAt,
		})
	}
	changed = changed || len(index) != len(s.index)
	s.index = index
	if changed {
		if err := s.saveIndexLocked(); err != nil {
			return Status{}, err
		}
	}
	slices.SortStableFunc(status.Files, func(a, b File) int { return int(b.ReceivedAt - a.ReceivedAt) })
	return status, nil
}

func (s *Store) Clear(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for name, known := range s.index {
		if known.ID != id {
			continue
		}
		if err := s.root.Remove(filepath.Join(filesDir, name)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		delete(s.index, name)
		return s.saveIndexLocked()
	}
	return nil
}
