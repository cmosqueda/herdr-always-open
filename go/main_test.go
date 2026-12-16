package main

import (
	"os"
	"testing"
)

// No test may write to the real log or state.
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "hao-test")
	if err != nil {
		panic(err)
	}
	os.Setenv("HERDR_AO_HOME", dir)
	code := m.Run()
	os.RemoveAll(dir)
	os.Exit(code)
}
