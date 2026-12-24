package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// The vault is an encrypted disk image that holds everything Relay keeps:
// messages, attachments, backups and the keys to the WhatsApp session. Its
// password is random and lives in the login keychain, so a copied folder, a
// backup drive or a stolen Mac that's switched off gives nothing away. While
// Relay runs, programs of the same user can still read it.

var vaultItem = "Relay vault" // its name in the keychain

type vault struct{ image, mount string }

// openVault mounts the vault in base, making it the first time, and returns
// the folder to work in. It never falls back to storing things unencrypted.
func openVault(base string) (*vault, error) {
	if err := os.MkdirAll(base, 0o700); err != nil {
		return nil, err
	}
	v := &vault{filepath.Join(base, "vault.sparsebundle"), filepath.Join(base, "data")}
	if mounted(v.mount) {
		return v, v.adopt(base)
	}
	if l, _ := os.ReadDir(v.mount); len(l) > 0 {
		return nil, fmt.Errorf("%s should be empty while the vault is closed; move its contents away first", v.mount)
	}
	if err := os.MkdirAll(v.mount, 0o700); err != nil {
		return nil, err
	}
	key, err := vaultKey()
	if err != nil {
		return nil, err
	}
	_, err = os.Stat(v.image) // it is a folder
	made := err == nil
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	switch {
	case made && key == "":
		return nil, errors.New("the vault's password is missing from your keychain, so its chats can't be opened. If it's lost for good, move vault.sparsebundle away and link WhatsApp again")
	case key == "":
		key = randomKey(32)
		if err = storeVaultKey(key); err != nil {
			return nil, err
		}
	}
	if !made {
		if err = hdiutil(key, "create", "-size", "500g", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-encryption", "AES-256", "-stdinpass", "-volname", "Relay", v.image); err != nil {
			return nil, fmt.Errorf("make the vault: %w", err)
		}
	}
	if err = hdiutil(key, "attach", "-stdinpass", "-nobrowse", "-owners", "on", "-mountpoint", v.mount, v.image); err != nil {
		return nil, fmt.Errorf("open the vault: %w", err)
	}
	if !mounted(v.mount) {
		return nil, errors.New("the vault didn't open")
	}
	if err = os.Chmod(v.mount, 0o700); err != nil {
		return nil, err
	}
	_ = os.WriteFile(filepath.Join(v.mount, ".metadata_never_index"), nil, 0o600) // keeps Spotlight out
	return v, v.adopt(base)
}

// adopt moves what an older version stored unencrypted into the vault.
func (v *vault) adopt(base string) error {
	var old []string
	for _, p := range []string{"config.json", "cert.pem", "key.pem", "AuthKey_*.p8", "relay.db*", "whatsapp.db*", "media", "avatars", "later", "backups"} {
		l, _ := filepath.Glob(filepath.Join(base, p))
		old = append(old, l...)
	}
	if len(old) == 0 {
		return nil
	}
	for _, p := range old { // copy everything first, so stopping halfway loses nothing
		to := filepath.Join(v.mount, filepath.Base(p))
		_ = os.RemoveAll(to)
		if out, err := exec.Command("/usr/bin/ditto", p, to).CombinedOutput(); err != nil {
			return fmt.Errorf("move %s into the vault: %w %s", filepath.Base(p), err, out)
		}
	}
	syscall.Sync()
	for _, p := range old {
		if err := os.RemoveAll(p); err != nil {
			return err
		}
	}
	return os.RemoveAll(filepath.Join(base, "tmp"))
}

func (v *vault) close() error {
	for range 5 {
		if exec.Command("/usr/bin/hdiutil", "detach", "-quiet", v.mount).Run() == nil || !mounted(v.mount) {
			return nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	return exec.Command("/usr/bin/hdiutil", "detach", "-quiet", "-force", v.mount).Run()
}

// mounted is true if dir is on another volume than its parent.
func mounted(dir string) bool {
	var a, b syscall.Stat_t
	return syscall.Stat(dir, &a) == nil && syscall.Stat(filepath.Dir(dir), &b) == nil && a.Dev != b.Dev
}

// hdiutil reads the password from its input, where other programs can't see it.
func hdiutil(key string, args ...string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	c := exec.CommandContext(ctx, "/usr/bin/hdiutil", args...)
	c.Stdin = strings.NewReader(key)
	out, err := c.CombinedOutput()
	if err != nil {
		return fmt.Errorf("%w %s", err, bytes.TrimSpace(out))
	}
	return nil
}

func account() string {
	if u, err := user.Current(); err == nil {
		return u.Username
	}
	return "relay"
}

// vaultKey is "" if there is none yet.
func vaultKey() (string, error) {
	out, err := exec.Command("/usr/bin/security", "find-generic-password", "-s", vaultItem, "-a", account(), "-w").Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 44 { // no such item
		return "", nil
	}
	if err != nil {
		return "", fmt.Errorf("your keychain is locked or didn't answer: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

func storeVaultKey(key string) error {
	c := exec.Command("/usr/bin/security", "-i") // commands from input keep the password out of the process list
	c.Stdin = strings.NewReader(fmt.Sprintf("add-generic-password -s %q -a %q -w %q\n", vaultItem, account(), key))
	if out, err := c.CombinedOutput(); err != nil {
		return fmt.Errorf("save the vault's password: %w %s", err, bytes.TrimSpace(out))
	}
	if got, err := vaultKey(); err != nil || got != key {
		return errors.New("the keychain didn't keep the vault's password")
	}
	return nil
}
