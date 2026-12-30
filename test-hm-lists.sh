#!/bin/bash
# Mirrorlist handling tests for hm: temporary files and a mocked API.
# Needs no root, network or real /etc/pacman.conf.
set -u

HM=$(dirname -- "$(readlink -f -- "$0")")/hm
T=$(mktemp -d) || exit 1
trap 'rm -rf -- "$T"' EXIT
mkdir "$T/bin" "$T/d"
LIST="$T/d/mirrorlist"
FAILED=0

sed "s|' /etc/pacman.conf\$|' $T/pacman.conf|" "$HM" > "$T/hm"
grep -qF "' $T/pacman.conf" "$T/hm" || { echo 'cannot redirect pacman.conf' >&2; exit 1; }
printf '[core]\nInclude = %s\n' "$LIST" > "$T/pacman.conf"

cat > "$T/bin/curl" <<MOCK
#!/bin/bash
while [[ \$# -gt 0 ]]; do [[ \$1 == -o ]] && out=\$2; shift; done
cp "$T/api.json" "\$out"
MOCK
printf '#!/bin/bash\n[[ $1 == -v ]] && exit 0\nexec "$@"\n' > "$T/bin/sudo"
chmod +x "$T"/bin/*

entry() {   # host delay
    printf '{"url":"https://%s/","protocol":"https","active":true,"last_sync":"x","completion_pct":1.0,"delay":%s}' "$1" "$2"
}
printf '{"urls":[%s,%s]}' "$(entry good.example 10)" "$(entry bad.example 99999)" > "$T/api.json"

run() {   # arguments for hm
    OUT=$(PATH="$T/bin:$PATH" HM_NOTIFY=never bash "$T/hm" "$@" 2>&1)
    RC=$?
}

check() {   # name expected-status expected-file-content
    if [[ "$RC" -eq "$2" ]] && cmp -s <(printf '%s' "$3") "$LIST"; then
        printf 'ok   %s\n' "$1"
    else
        printf 'FAIL %s (status %s)\n%s\n' "$1" "$RC" "$OUT"
        cat "$LIST"
        FAILED=1
    fi
}

good='Server = https://good.example/$repo'
gone='Server = https://gone.example/$repo'

printf '%s\n' "#UH#$gone" "$good" > "$LIST"
run
check 'disabled mirror unknown to the API stays disabled' 0 "#UH#$gone"$'\n'"$good"$'\n'

run --clean
check '--clean enables it again' 0 "$gone"$'\n'"$good"$'\n'

for line in 'Server=https://%s.example/$repo' '  Server  =  https://%s.example/$repo  '; do
    g=$(printf "$line" good)
    b=$(printf "$line" bad)
    printf '%s\n' "$g" "$b" > "$LIST"
    run
    check "disable: '$b'" 0 "$g"$'\n'"#UH#$b"$'\n'
    run --clean
    check "--clean: '$b'" 0 "$g"$'\n'"$b"$'\n'
done

# A change made after hm has read the list: simulated when the staging file is created.
cat > "$T/bin/mktemp" <<MOCK
#!/bin/bash
[[ "\$*" == *.hm-stage.* ]] && echo '# edited' >> "$LIST"
exec $(command -v mktemp) "\$@"
MOCK
chmod +x "$T/bin/mktemp"

bad='Server = https://bad.example/$repo'
printf '%s\n' "$good" "$bad" > "$LIST"
run
check 'concurrent edit is not overwritten' 1 "$good"$'\n'"$bad"$'\n# edited\n'

printf '%s\n' "$good" "#UH#$bad" > "$LIST"
run --clean
check 'concurrent edit is not overwritten by --clean' 1 "$good"$'\n'"#UH#$bad"$'\n# edited\n'

exit "$FAILED"
