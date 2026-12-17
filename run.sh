#!/usr/bin/env bash
# Keep the launch in one block so bash reads it before starting a piped run.
(
  set -euo pipefail
  umask 077
  base=https://raw.githubusercontent.com/steadyllm/reality_domain/main
  work=$(mktemp -d)
  cleanup() {
    rm -rf -- "${work:?}"
  }
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  fetch() {
    local name=$1 expected=$2 url=${3:-$base/$1} actual
    curl -qfsSL "$url" -o "$work/$name" --proto '=https' \
      --connect-timeout 10 --max-time 60 --retry 2
    if command -v sha256sum >/dev/null 2>&1; then
      actual=$(sha256sum < "$work/$name")
      actual=${actual%% *}
    elif command -v "${OPENSSL:-openssl}" >/dev/null 2>&1; then
      actual=$("${OPENSSL:-openssl}" dgst -sha256 < "$work/$name")
      actual=${actual##* }
    else
      echo 'Missing sha256sum or OpenSSL. Cannot verify downloads.' >&2
      exit 1
    fi
    if [ "$actual" != "$expected" ]; then
      printf 'SHA-256 mismatch for %s. Please retry later.\n' "$name" >&2
      exit 1
    fi
  }

  # Update both hashes with the scripts. Fail closed if main changes mid-run.
  fetch reality_target_check.sh ec1a0241e6272c2bc9e245f691b3f2cac149f592cf91ca7669c8a8d4d5fc05ee
  fetch reality_cn.pl a2e9be1f60070f32147003ed3262c3a239051acff91db28f1c9c94b4568ac552

  # Debian's perl-base omits some standard modules. Load only missing pure
  # Perl modules from a pinned Perl 5.42.2 tree, after verifying every file.
  if ! perl -MFile::Temp -MSocket=inet_pton -e 1 2>/dev/null; then
    echo 'Perl with File::Temp and Socket is required. Debian/Ubuntu: apt-get install perl' >&2
    exit 1
  fi
  core=https://raw.githubusercontent.com/Perl/perl5/b62845c7186b0b6a8e4e83419e6b5ef64ceef3ed/cpan
  if ! perl -MJSON::PP -e 1 2>/dev/null; then
    mkdir -p "$work/lib/JSON/PP"
    fetch lib/JSON/PP.pm 118c7968259493f8e0270a5b4744b1a0223292dc0d9acd896d9be89a17beb47a \
      "$core/JSON-PP/lib/JSON/PP.pm"
    fetch lib/JSON/PP/Boolean.pm 208f2e406ef2b2d1090f812a6aad724b78178d7409f2b136184285e09cb2596f \
      "$core/JSON-PP/lib/JSON/PP/Boolean.pm"
  fi
  if ! perl -MTime::Local -e 1 2>/dev/null; then
    mkdir -p "$work/lib/Time"
    fetch lib/Time/Local.pm 971d5663b7d09f025fadea66b0785e340b10018021f7ae73ddffef91bcd48432 \
      "$core/Time-Local/lib/Time/Local.pm"
  fi
  if [ -d "$work/lib" ]; then
    export PERL5LIB="$work/lib${PERL5LIB:+:$PERL5LIB}"
  fi
  bash "$work/reality_target_check.sh" --cn "$@"
) </dev/null
