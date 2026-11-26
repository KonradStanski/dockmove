#!/bin/sh
set -eu

if [ "$#" -lt 2 ]; then
    echo "usage: install-bazel.sh <dockmove> <payload> [--prefix <path>] [--bindir <path>] [--destdir <path>]" >&2
    exit 2
fi

binary=$1
payload=$2
shift 2

prefix=${PREFIX:-/usr/local}
bindir=${BINDIR:-}
destdir=${DESTDIR:-}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix|--bindir|--destdir)
            if [ "$#" -lt 2 ]; then
                echo "missing value for $1" >&2
                exit 2
            fi
            case "$1" in
                --prefix) prefix=$2 ;;
                --bindir) bindir=$2 ;;
                --destdir) destdir=$2 ;;
            esac
            shift 2
            ;;
        *)
            echo "unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ -z "$bindir" ]; then
    bindir=${prefix%/}/bin
fi
case "$bindir" in
    /*) ;;
    *) echo "bindir must be absolute: $bindir" >&2; exit 2 ;;
esac
case "$destdir" in
    ""|/*) ;;
    *) echo "destdir must be absolute: $destdir" >&2; exit 2 ;;
esac

destination=${destdir%/}$bindir
install -d "$destination"
install -m 755 "$binary" "$destination/dockmove"
install -m 755 "$payload" "$destination/dockmove-payload.dylib"
codesign -s - --force "$destination/dockmove"
codesign -s - --force "$destination/dockmove-payload.dylib"
printf 'Installed dockmove to %s\n' "$destination"
