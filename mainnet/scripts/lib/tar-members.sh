# shellcheck shell=bash
# Helpers for the archive validators. Source this file; callers define fail().

# tar_members <archive.tar.gz> <output-file>: write one line per archive member,
# "<type><TAB><name>", without extracting anything. <type> is GNU tar's
# listing type character: "-" regular file, "d" directory, "l" symbolic link,
# "h" hard link, "c"/"b" device, "p" FIFO. Names are listed C-quoted, so they
# are delimited exactly; a name containing a quote, backslash or control
# character keeps a backslash escape.
tar_members() {
  local archive="$1" output="$2" listing
  listing="$(mktemp)"
  if ! tar --list --verbose --numeric-owner --quoting-style=c \
      -zf "$archive" >"$listing" 2>/dev/null; then
    rm -f "$listing"
    fail "cannot read the archive (not a gzip-compressed tar file, or truncated): $archive"
  fi
  # The fields before the name (mode, owner, size, date) never contain a quote.
  awk '
    {
      start = index($0, "\"")
      if (start == 0) { print "?\t" $0; next }
      rest = substr($0, start + 1)
      type = substr($0, 1, 1)
      if (type == "-" || type == "d") {
        if (substr(rest, length(rest)) != "\"") { print "?\t" $0; next }
        name = substr(rest, 1, length(rest) - 1)
      } else {
        # Links and special files are rejected by type; keep a readable name.
        end = index(rest, "\"")
        name = end ? substr(rest, 1, end - 1) : rest
      }
      print type "\t" name
    }' "$listing" >"$output"
  rm -f "$listing"
}
