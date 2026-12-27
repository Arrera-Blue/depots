#!/bin/bash
# Compile un paquet du dépôt Arrera. À lancer sous le compte "builder".
#
#   build-package.sh <paquet> [version-fedora]
#
# Lit packages/<paquet>/meta.toml dans $ARRERA_GIT (copie du dépôt Git "depots"),
# compile dans des conteneurs Fedora jetables, puis dépose RPM, SRPM et journaux dans
# $ARRERA_STAGING/<id>/. Ne signe rien et ne publie rien : c'est le travail de "signer".
set -euo pipefail

ARRERA_GIT="${ARRERA_GIT:-/srv/arrera/git/depots}"
ARRERA_STAGING="${ARRERA_STAGING:-/srv/arrera/staging}"
ARRERA_LOGS="${ARRERA_LOGS:-/srv/arrera/logs}"
ARRERA_CACHE="${ARRERA_CACHE:-/srv/arrera/cache}"
VENDOR="arrera"
MEM="${ARRERA_BUILD_MEM:-4g}"        # mémoire max d'un conteneur de compilation (x86_64)
TMPFS="${ARRERA_BUILD_TMPFS:-3g}"    # taille du tmpfs de compilation
CPUS="${ARRERA_BUILD_CPUS:-4}"
# aarch64 sous QEMU : chaque processus consomme plus de mémoire. Moins de tâches
# parallèles et un peu plus de mémoire (blue-hub manquait de mémoire avec 4 Go et 6 tâches).
MEM_ARM="${ARRERA_BUILD_MEM_ARM:-5g}"
JOBS_ARM="${ARRERA_BUILD_JOBS_ARM:-2}"

die() { echo "ERREUR : $*" >&2; exit 1; }

# --- Validation des arguments (rien n'est exécuté tel quel) ---
PKG="${1:-}"; REL="${2:-44}"
[[ "$PKG" =~ ^[a-z0-9][a-z0-9._+-]{0,99}$ ]] || die "nom de paquet invalide"
[[ "$REL" =~ ^(44|46)$ ]] || die "version Fedora non prise en charge : $REL"
META="$ARRERA_GIT/packages/$PKG/meta.toml"
[[ -f "$META" ]] || die "paquet inconnu : $PKG"

# --- Lecture de meta.toml (valeurs vérifiées) ---
eval "$(python3 -I - "$META" <<'EOF'
import sys, tomllib, re, shlex
m = tomllib.load(open(sys.argv[1], "rb"))
s = m["source"]
checks = {
    "git":    r"https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.git",
    "commit": r"[0-9a-f]{40}",
    "spec":   r"[A-Za-z0-9._/+-]+\.spec",
    "mode":   r"git-archive|spectool",
}
for k, rx in checks.items():
    v = str(s.get(k, ""))
    if not re.fullmatch(rx, v) or ".." in v:
        sys.exit("meta.toml : valeur invalide pour %s" % k)
    print("SRC_%s=%s" % (k.upper(), shlex.quote(v)))
EOF
)"

ID="$(date +%Y%m%d-%H%M%S)-$PKG-f$REL"
OUT="$ARRERA_STAGING/$ID"; LOG="$ARRERA_LOGS/$ID"
WORK="$(mktemp -d "${HOME}/work.XXXXXX")"
TAG="localhost/arrera-build-$ID"
trap 'podman rm -f "a-$ID" >/dev/null 2>&1 || true; podman rmi -f "$TAG-x86_64" "$TAG-aarch64" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
# Pas de chmod sur $OUT/$LOG : builder n'est pas membre du groupe signer, et chmod
# retirerait alors le bit setgid hérité du parent (groupe signer). umask 027 = mode 750.
umask 027
mkdir -p "$OUT" "$LOG" "$WORK/src" "$WORK/out"
exec > >(tee -a "$LOG/build.log") 2>&1

echo "== Compilation $ID"
echo "   source : $SRC_GIT @ $SRC_COMMIT ($SRC_SPEC, mode $SRC_MODE)"
START=$(date +%s)

# --- Récupération des sources au commit exact ---
git -C "$WORK/src" init -q
git -C "$WORK/src" fetch -q --depth 1 "$SRC_GIT" "$SRC_COMMIT"
git -C "$WORK/src" -c advice.detachedHead=false checkout -q FETCH_HEAD
[[ "$(git -C "$WORK/src" rev-parse HEAD)" == "$SRC_COMMIT" ]] || die "commit inattendu"
[[ -f "$WORK/src/$SRC_SPEC" ]] || die "spec absent : $SRC_SPEC"

IMG="registry.fedoraproject.org/fedora:$REL"

# Étape 1 (avec réseau) : outils, dépendances, SRPM. Le résultat devient une image temporaire.
prepare() {  # $1 = x86_64|aarch64
    local arch="$1" parch; [[ $arch == x86_64 ]] && parch=amd64 || parch=arm64
    local cache="$ARRERA_CACHE/dnf-f$REL-$arch"; mkdir -p "$cache"
    echo "== [$arch] préparation (dépendances)"
    podman run --name "a-$ID" --arch "$parch" --pull=newer \
        -v "$WORK/src:/src:ro,Z" -v "$WORK/out:/out:Z" -v "$cache:/var/cache/libdnf5:Z" \
        -e SPEC="$SRC_SPEC" -e MODE="$SRC_MODE" -e VENDOR="$VENDOR" -e ARCH="$arch" \
        "$IMG" bash -euo pipefail -c '
        echo "keepcache=True" >> /etc/dnf/dnf.conf
        dnf -q -y install rpm-build rpmdevtools rpmlint git-core dnf5-plugins >/dev/null
        if [[ $ARCH == x86_64 ]]; then
            mkdir -p /tmp/top/SOURCES /tmp/top/SPECS
            cp "/src/$SPEC" /tmp/top/SPECS/
            N=$(rpmspec -q --srpm --qf "%{name}" "/src/$SPEC"); V=$(rpmspec -q --srpm --qf "%{version}" "/src/$SPEC")
            if [[ $MODE == git-archive ]]; then
                git config --global --add safe.directory /src
                git -C /src archive --format=tar.gz --prefix="$N-$V/" -o "/tmp/top/SOURCES/$N-$V.tar.gz" HEAD
            fi
            cp -n /src/* /tmp/top/SOURCES/ 2>/dev/null || true      # patchs et sources locales
            if [[ $MODE == spectool ]]; then spectool -g -C /tmp/top/SOURCES "/tmp/top/SPECS/$(basename "$SPEC")"; fi
            rpmbuild -bs --define "_topdir /tmp/top" --define "vendor $VENDOR" "/tmp/top/SPECS/$(basename "$SPEC")"
            cp /tmp/top/SRPMS/*.src.rpm /out/
        fi
        dnf -q -y builddep /out/*.src.rpm >/dev/null
        dnf clean packages >/dev/null 2>&1 || true
    '
    podman commit -q "a-$ID" "$TAG-$arch" >/dev/null
    podman rm -f "a-$ID" >/dev/null
}

# Étape 2 (sans réseau) : compilation dans un tmpfs, puis rpmlint.
build() {  # $1 = x86_64|aarch64
    local arch="$1" parch; [[ $arch == x86_64 ]] && parch=amd64 || parch=arm64
    local t0=$(date +%s) mem="$MEM" jobs=""
    [[ $arch == aarch64 ]] && { mem="$MEM_ARM"; jobs="$JOBS_ARM"; }
    echo "== [$arch] compilation (sans réseau, mémoire $mem)"
    rm -rf "$WORK/out/$arch"; mkdir -p "$WORK/out/$arch"
    # Pas de « set -e » implicite ici : la fonction est appelée dans un « if », où bash
    # l'ignore. Chaque étape est donc vérifiée explicitement.
    if ! podman run --rm --arch "$parch" --network=none --memory="$mem" --cpus="$CPUS" \
        --tmpfs "/build:rw,exec,size=$TMPFS" -v "$WORK/out:/out:Z" \
        -e VENDOR="$VENDOR" -e ARCH="$arch" -e JOBS="$jobs" \
        "$TAG-$arch" bash -euo pipefail -c '
        extra=(); [[ "$JOBS" =~ ^[0-9]+$ ]] && extra=(--define "_smp_ncpus_max $JOBS")
        rpmbuild --rebuild --define "_topdir /build" --define "vendor $VENDOR" "${extra[@]}" /out/*.src.rpm
        find /build/RPMS -name "*.rpm" -exec cp {} "/out/$ARCH/" \;
        rpmlint /out/*.src.rpm /out/$ARCH/*.rpm > "/out/rpmlint-$ARCH.log" 2>&1 || true
    '; then
        echo "   ÉCHEC $arch après $(( $(date +%s) - t0 )) s"
        echo "$arch ECHEC $(( $(date +%s) - t0 ))" >> "$LOG/durees.txt"
        return 1
    fi
    if ! compgen -G "$WORK/out/$arch/*.rpm" >/dev/null; then
        echo "   ÉCHEC $arch : aucun RPM produit"; return 1
    fi
    echo "   durée $arch : $(( $(date +%s) - t0 )) s"
    echo "$arch $(( $(date +%s) - t0 ))" >> "$LOG/durees.txt"
}

prepare x86_64
build x86_64 || die "échec x86_64 : voir $LOG/build.log"

# Que des noarch ? Alors pas de compilation ARM.
if ls "$WORK/out/x86_64/"*.rpm | grep -qv '\.noarch\.rpm$'; then
    prepare aarch64
    if ! build aarch64; then
        echo "== [aarch64] échec, nouvelle tentative"
        build aarch64 || die "échec aarch64 (deux tentatives) : voir $LOG/build.log"
    fi
    rm -f "$WORK/out/aarch64/"*.noarch.rpm      # on garde les noarch de x86_64
    compgen -G "$WORK/out/aarch64/*.aarch64.rpm" >/dev/null \
        || die "aucun RPM aarch64 alors que le paquet est natif : publication refusée"
    NOARCH_ONLY=false
else
    echo "== Uniquement des noarch : pas de compilation aarch64"
    NOARCH_ONLY=true
fi

# --- Contrôle du champ Vendor ---
for f in "$WORK"/out/*.src.rpm "$WORK"/out/*/*.rpm; do
    v=$(rpm -qp --qf '%{VENDOR}' "$f" 2>/dev/null)
    [[ "$v" == "$VENDOR" ]] || die "Vendor incorrect dans $(basename "$f") : '$v'"
done

# --- Dépôt dans la zone d'attente ---
cp "$WORK"/out/*.src.rpm "$OUT/"
cp "$WORK"/out/x86_64/*.rpm "$OUT/"
compgen -G "$WORK/out/aarch64/*.rpm" >/dev/null && cp "$WORK"/out/aarch64/*.rpm "$OUT/"
cp "$WORK"/out/rpmlint-*.log "$LOG/"
cat > "$OUT/build.json" <<EOF
{"id": "$ID", "package": "$PKG", "fedora": "$REL", "origin": "git",
 "git": "$SRC_GIT", "commit": "$SRC_COMMIT", "spec": "$SRC_SPEC",
 "noarch_only": $NOARCH_ONLY, "vendor": "$VENDOR", "duration_s": $(( $(date +%s) - START ))}
EOF
chmod 640 "$OUT"/*
echo "== Terminé : $OUT"
ls -1 "$OUT"
