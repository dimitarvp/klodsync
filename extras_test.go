package main

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

// rsync's --itemize-changes lines as a dry run prints them: only regular files
// that travel count, in either direction; a "+" code means the receiver lacks it.
func TestItemizedFiles(t *testing.T) {
	listing := strings.Join([]string{
		"created directory /hub/hooks",
		"cd+++++++++ ./",
		".d..t...... sub/",
		">f+++++++++ a b.txt",
		">f.st...... sub/same.txt",
		"<f+++++++++ sent-new.txt",
		"<f..t...... sent-old.txt",
		"cL+++++++++ link -> a b.txt",
		".f...p..... attrs-only.txt",
		">f+++++++ short-code.txt",
		"",
	}, "\n")
	want := []itemizedFile{
		{"a b.txt", true},
		{"sub/same.txt", false},
		{"sent-new.txt", true},
		{"sent-old.txt", false},
		{"short-code.txt", true},
	}
	if got := itemizedFiles(listing); !slices.Equal(got, want) {
		t.Errorf("got %+v\nwant %+v", got, want)
	}
}

func TestBucketPreview(t *testing.T) {
	news := func(paths ...string) []itemizedFile {
		out := make([]itemizedFile, 0, len(paths))
		for _, p := range paths {
			out = append(out, itemizedFile{p, true})
		}
		return out
	}
	cases := []struct {
		name     string
		down, up []itemizedFile
		lines    []string
		hubWrite string
	}{
		{"both empty", nil, nil, []string{"hooks: nothing to do"}, ""},
		{"down only", news("a", "b"), nil, []string{"hooks: ↓2 ↑0"}, ""},
		{
			"a file the downward step brings is not sent back up",
			[]itemizedFile{{"same-time.md", false}},
			[]itemizedFile{{"same-time.md", false}},
			[]string{"hooks: ↓1 ↑0"},
			"",
		},
		{
			"new and replacing files going up",
			nil,
			[]itemizedFile{{"new.sh", true}, {"old.sh", false}},
			[]string{"hooks: ↓0 ↑2 (1 of them replace a file on the hub)", "    old.sh"},
			"hooks ↑2 (1 replace a file there)",
		},
		{
			"only new files going up",
			nil,
			news("x"),
			[]string{"hooks: ↓0 ↑1 (0 of them replace a file on the hub)"},
			"hooks ↑1 (0 replace a file there)",
		},
	}
	for _, c := range cases {
		lines, hubWrite := bucketPreview("hooks", c.down, c.up)
		if !slices.Equal(lines, c.lines) || hubWrite != c.hubWrite {
			t.Errorf("%s: got %q / %q, want %q / %q", c.name, lines, hubWrite, c.lines, c.hubWrite)
		}
	}
}

// Past ten replacing files the list stops and counts the rest.
func TestBucketPreviewCapsTheNames(t *testing.T) {
	up := make([]itemizedFile, 0, 13)
	for i := range 13 {
		up = append(up, itemizedFile{fmt.Sprintf("f%02d", i), false})
	}
	lines, _ := bucketPreview("plugins", nil, up)
	if len(lines) != 12 || lines[10] != "    f09" || lines[11] != "    … and 3 more" {
		t.Errorf("got %q", lines)
	}
}
