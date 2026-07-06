#!/usr/bin/env bash
#
# sanitize_filenames.sh — rename files/folders so names only contain [a-zA-Z0-9_-].
#
# Rules:
#   * Accented/Latin characters are transliterated to ASCII (é->e, ç->c,
#     ø->o, ß->ss, ...) via iconv before anything else.
#   * Every remaining character not in [a-zA-Z0-9_-] becomes '_'.
#   * File extensions (text after the last '.') are left untouched.
#   * Leading and trailing '_' are stripped from the (extension-less) name.
#   * Internal '_' runs are preserved (e.g. "Calmpthout_1_3__1852" stays as-is).
#
# Usage:
#   sanitize_filenames.sh [-s|--simulate] [-r|--recursive] [-c|--collapse] [DIR ...]
#
#   -c / --collapse   collapse runs of '_' to a single '_' (e.g. "a___b" -> "a_b").
#
# With no DIR, the current directory is scanned. Only the entries inside DIR are
# renamed (DIR itself is left alone).

set -u

simulate=0
recursive=0
collapse=0
dirs=()

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--simulate)  simulate=1 ;;
        -r|--recursive) recursive=1 ;;
        -c|--collapse)  collapse=1 ;;
        -h|--help)      usage 0 ;;
        --)             shift; while [[ $# -gt 0 ]]; do dirs+=("$1"); shift; done; break ;;
        -*)             echo "Unknown option: $1" >&2; usage 1 ;;
        *)              dirs+=("$1") ;;
    esac
    shift
done

[[ ${#dirs[@]} -eq 0 ]] && dirs=(".")

# Make [^a-zA-Z0-9_-] match whole (multibyte) characters, not bytes.
export LC_ALL="${LC_ALL:-C.UTF-8}"

# Compute the sanitized basename for a single name.
#   $1 = original name (no directory part)
#   $2 = "dir" if the entry is a directory (extension handling disabled)
sanitize_name() {
    local name="$1" is_dir="$2"
    local base ext

    if [[ "$is_dir" != "dir" && "$name" == ?*.* ]]; then
        # Split at the last dot; keep the extension untouched.
        ext=".${name##*.}"
        base="${name%.*}"
    else
        ext=""
        base="$name"
    fi

    # Transliterate accented/Latin characters to ASCII (é->e, ç->c, ...).
    # Fall back to the original text if iconv can't handle it.
    local translit
    if translit="$(printf '%s' "$base" | iconv -f UTF-8 -t ASCII//TRANSLIT 2>/dev/null)"; then
        base="$translit"
    fi
    # Replace every disallowed character with '_'.
    base="$(printf '%s' "$base" | sed 's/[^a-zA-Z0-9_-]/_/g')"
    # Optionally collapse runs of '_' into a single '_'.
    if [[ $collapse -eq 1 ]]; then
        base="$(printf '%s' "$base" | sed 's/__*/_/g')"
    fi
    # Strip leading and trailing underscores.
    base="${base#"${base%%[!_]*}"}"
    base="${base%"${base##*[!_]}"}"

    printf '%s%s' "$base" "$ext"
}

# Rename (or report) the entries directly inside a directory.
process_dir() {
    local dir="$1"
    local path name is_dir newname target

    for path in "$dir"/*; do
        [[ -e "$path" || -L "$path" ]] || continue   # skip if glob matched nothing
        name="$(basename -- "$path")"

        is_dir="file"
        [[ -d "$path" && ! -L "$path" ]] && is_dir="dir"

        # Recurse first (depth-first) so parent renames don't invalidate paths.
        if [[ $recursive -eq 1 && "$is_dir" == "dir" ]]; then
            process_dir "$path"
        fi

        newname="$(sanitize_name "$name" "$is_dir")"

        if [[ -z "$newname" ]]; then
            echo "SKIP  (empty result): $path" >&2
            continue
        fi
        if [[ "$newname" == "$name" ]]; then
            continue
        fi

        target="$dir/$newname"
        if [[ -e "$target" || -L "$target" ]]; then
            echo "SKIP  (target exists): $name -> $newname" >&2
            continue
        fi

        if [[ $simulate -eq 1 ]]; then
            echo "WOULD: $name -> $newname"
        else
            mv -n -- "$path" "$target" && echo "RENAM: $name -> $newname"
        fi
    done
}

for d in "${dirs[@]}"; do
    if [[ ! -d "$d" ]]; then
        echo "Not a directory: $d" >&2
        continue
    fi
    process_dir "$d"
done
