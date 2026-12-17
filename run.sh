#!/usr/bin/env bash
# Keep the launch in one block so bash reads it before starting a piped run.
(
  set -euo pipefail
  umask 077
  base=https://raw.githubusercontent.com/steadyllm/reality_domain/main
  work=$(mktemp -d)
  cleanup() {
    rm -f -- "$work/reality_target_check.sh" "$work/reality_cn.pl"
    rmdir -- "$work"
  }
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  fetch() {
    local name=$1 expected=$2 actual
    curl -qfsSL "$base/$name" -o "$work/$name" --proto '=https' \
      --connect-timeout 10 --max-time 60 --retry 2
    actual=$(perl -MDigest::SHA -e 'print Digest::SHA->new(256)->addfile(\*STDIN)->hexdigest' < "$work/$name")
    if [ "$actual" != "$expected" ]; then
      printf 'SHA-256 mismatch for %s. Please retry later.\n' "$name" >&2
      exit 1
    fi
  }

  # Update both hashes with the scripts. Fail closed if main changes mid-run.
  fetch reality_target_check.sh ec1a0241e6272c2bc9e245f691b3f2cac149f592cf91ca7669c8a8d4d5fc05ee
  fetch reality_cn.pl 7c934255cc95e75c13a57ba53ec0f53d3a07d8dd3849885dfb2e6c9bc44ae4b8
  bash "$work/reality_target_check.sh" --cn "$@"
) </dev/null
