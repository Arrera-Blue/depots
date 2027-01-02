#!/bin/bash
# Compile un paquet du dépôt Arrera.
#
# Sur le VPS (compte "builder") :
#   build-package.sh <paquet> [version-fedora]
#       x86_64 compilé sur le VPS, aarch64 compilé sur une machine ARM native de
#       GitHub Actions (workflow build-aarch64.yml), puis vérifié par le VPS.
#   ARRERA_ARM=qemu build-package.sh <paquet> [version-fedora]
#       Secours : aarch64 émulé par QEMU sur le VPS (lent, 16 à 23 fois plus).
#   build-package.sh --local <archive.tar> <paquet> [version-fedora]
#   build-package.sh --srpm <fichier.src.rpm> <paquet> [version-fedora]
#       Compile un dossier envoyé par arrera-repo (archive tar : .spec + sources) ou un
#       SRPM. aarch64 par QEMU (GitHub ne compile que ce qui est dans Git). Un tel paquet
#       ne peut jamais être promu dans stable.
#   ARRERA_BUILD_ID=<id> impose l'identifiant (donné par la file d'attente).
#
# Dans GitHub Actions (appelé par le workflow, jamais à la main) :
#   build-package.sh --ci <id> <paquet> <version-fedora> <image> <commit>
#
# Lit packages/<paquet>/meta.toml, compile dans des conteneurs Fedora jetables, puis
# dépose RPM, SRPM et journaux dans $ARRERA_STAGING/<id>/. Ne signe rien et ne publie
# rien : c'est le travail de "signer". La clé GPG ne va jamais sur GitHub.
set -euo pipefail

VENDOR="arrera"
GH_REPO="Arrera-Blue/depots"
GH_WORKFLOW="build-aarch64.yml"
die() { echo "ERREUR : $*" >&2; exit 1; }

# --- Mode et arguments (rien n'est exécuté tel quel) ---
if [[ "${1:-}" == "--ci" ]]; then
    MODE=ci
    ID="${2:-}"; PKG="${3:-}"; REL="${4:-}"; IMG="${5:-}"; WANT_COMMIT="${6:-}"
    [[ "$WANT_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "commit invalide"
else
    MODE=vps; ORIGIN=git; LOCAL_FILE=""
    case "${1:-}" in
        --local) ORIGIN=local; LOCAL_FILE="${2:-}"; shift 2 ;;
        --srpm)  ORIGIN=srpm;  LOCAL_FILE="${2:-}"; shift 2 ;;
    esac
    PKG="${1:-}"; REL="${2:-44}"
    if [[ $ORIGIN != git ]]; then
        [[ -f "$LOCAL_FILE" ]] || die "fichier introuvable : $LOCAL_FILE"
        LOCAL_FILE="$(realpath "$LOCAL_FILE")"
    fi
fi
[[ "$PKG" =~ ^[a-z0-9][a-z0-9._+-]{0,99}$ ]] || die "nom de paquet invalide"
[[ "$REL" =~ ^(44|46)$ ]] || die "version Fedora non prise en charge : $REL"

if [[ $MODE == ci ]]; then
    [[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[a-z0-9._+-]+-f(44|46)$ && "$ID" == *"-$PKG-f$REL" ]] \
        || die "identifiant invalide"
    [[ "$IMG" =~ ^registry\.fedoraproject\.org/fedora@sha256:[0-9a-f]{64}$ ]] || die "image invalide"
    ARRERA_GIT="$(cd "$(dirname "$0")/.." && pwd)"
    OUT="${ARRERA_CI_OUT:-$PWD/out}"; LOG="$OUT/logs"
    WORK="$(mktemp -d "${RUNNER_TEMP:-/tmp}/work.XXXXXX")"
    read -r -a PODMAN <<< "${ARRERA_PODMAN:-podman}"
    TMPFS="${ARRERA_BUILD_TMPFS:-8g}"
else
    ARRERA_GIT="${ARRERA_GIT:-/srv/arrera/git/depots}"
    ARRERA_STAGING="${ARRERA_STAGING:-/srv/arrera/staging}"
    ARRERA_LOGS="${ARRERA_LOGS:-/srv/arrera/logs}"
    ARRERA_CACHE="${ARRERA_CACHE:-/srv/arrera/cache}"
    ARRERA_ARM="${ARRERA_ARM:-github}"
    [[ "$ARRERA_ARM" =~ ^(github|qemu)$ ]] || die "ARRERA_ARM doit valoir github ou qemu"
    ID="${ARRERA_BUILD_ID:-$(date +%Y%m%d-%H%M%S)-$PKG-f$REL}"
    [[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[a-z0-9._+-]+-f(44|46)$ && "$ID" == *"-$PKG-f$REL" ]] \
        || die "identifiant invalide : $ID"
    [[ $ORIGIN != git ]] && ARRERA_ARM=qemu      # GitHub ne compile que depuis Git
    OUT="$ARRERA_STAGING/$ID"; LOG="$ARRERA_LOGS/$ID"
    WORK="$(mktemp -d "${HOME}/work.XXXXXX")"
    PODMAN=(podman)
    TMPFS="${ARRERA_BUILD_TMPFS:-3g}"
    MEM="${ARRERA_BUILD_MEM:-4g}"; CPUS="${ARRERA_BUILD_CPUS:-4}"
    # aarch64 sous QEMU : chaque processus consomme plus de mémoire (blue-hub manquait
    # de mémoire avec 4 Go et 6 tâches).
    MEM_ARM="${ARRERA_BUILD_MEM_ARM:-5g}"; JOBS_ARM="${ARRERA_BUILD_JOBS_ARM:-2}"
fi
[[ $MODE == ci ]] && ORIGIN=git
META="$ARRERA_GIT/packages/$PKG/meta.toml"
if [[ $ORIGIN == git ]]; then
[[ -f "$META" ]] || die "paquet inconnu : $PKG"

# --- Lecture de meta.toml (valeurs vérifiées) ---
# [source.f<version>] remplace le commit pour une version de Fedora (ex. [source.f46]).
# archive    : nom de l'archive Source0 si ce n'est pas le Name du .spec (plusieurs .spec
#              qui partagent une archive, comme arrera-branding).
# subprojects: dossiers ajoutés à l'archive (sous-module Git ou wrap Meson « wrap-git »),
#              toujours figés par l'empreinte d'un commit.
META_VARS="$(python3 -I - "$META" "$REL" <<'EOF'
import sys, tomllib, re, shlex
m = tomllib.load(open(sys.argv[1], "rb"))
rel = sys.argv[2]
s = m["source"]
known = {"git", "commit", "spec", "mode", "archive", "subprojects"}
tables = {k for k, v in s.items() if isinstance(v, dict)}
for k in tables:
    if not re.fullmatch(r"f(44|46)", k):
        sys.exit("meta.toml : table inconnue [source.%s]" % k)
    if set(s[k]) != {"commit"}:
        sys.exit("meta.toml : [source.%s] ne peut contenir que commit" % k)
if set(s) - known - tables:
    sys.exit("meta.toml : clé inconnue dans [source] : %s" % ", ".join(sorted(set(s) - known - tables)))
vals = {k: s.get(k, "") for k in ("git", "commit", "spec", "mode", "archive")}
vals["commit"] = s.get("f" + rel, {}).get("commit", vals["commit"])
checks = {
    "git":     r"https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.git",
    "commit":  r"[0-9a-f]{40}",
    "spec":    r"[A-Za-z0-9._/+-]+\.spec",
    "mode":    r"git-archive|spectool",
    "archive": r"|[A-Za-z0-9][A-Za-z0-9._+-]{0,99}",
}
for k, rx in checks.items():
    v = str(vals[k])
    if not re.fullmatch(rx, v) or ".." in v:
        sys.exit("meta.toml : valeur invalide pour %s" % k)
    print("SRC_%s=%s" % (k.upper(), shlex.quote(v)))
subs = s.get("subprojects", [])
if not isinstance(subs, list) or any(
        not isinstance(p, str) or not re.fullmatch(r"[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*", p)
        or ".." in p.split("/") for p in subs):
    sys.exit("meta.toml : valeur invalide pour subprojects")
if subs and vals["mode"] != "git-archive":
    sys.exit("meta.toml : subprojects demande mode = \"git-archive\"")
print("SRC_SUBPROJECTS=(%s)" % " ".join(shlex.quote(p) for p in subs))
EOF
)" || die "meta.toml refusé : $META"
eval "$META_VARS"
else
    SRC_GIT=""; SRC_COMMIT=""; SRC_SPEC=""; SRC_MODE="$ORIGIN"; SRC_ARCHIVE=""; SRC_SUBPROJECTS=()
fi
if [[ $MODE == ci && "$SRC_COMMIT" != "$WANT_COMMIT" ]]; then
    die "meta.toml de main ($SRC_COMMIT) différent du commit demandé par le VPS ($WANT_COMMIT)"
fi

TAG="localhost/arrera-build-$ID"
cleanup() {
    "${PODMAN[@]}" rm -f "a-$ID" >/dev/null 2>&1 || true
    "${PODMAN[@]}" rmi -f "$TAG-x86_64" "$TAG-aarch64" >/dev/null 2>&1 || true
    rm -rf "$WORK" 2>/dev/null || true
    # Zone d'attente incomplète : on ne laisse rien que "signer" pourrait prendre.
    if [[ $MODE == vps && -d "$OUT" && ! -f "$OUT/build.json" ]]; then rm -rf "${OUT:?}"; fi
}
trap cleanup EXIT
trap 'exit 143' TERM INT          # annulation : passe par cleanup
# Pas de chmod sur $OUT/$LOG : builder n'est pas membre du groupe signer, et chmod
# retirerait alors le bit setgid hérité du parent (groupe signer). umask 027 = mode 750.
[[ $MODE == vps ]] && umask 027
mkdir -p "$OUT" "$LOG" "$WORK/src" "$WORK/out"
exec > >(tee -a "$LOG/build.log") 2>&1

echo "== Compilation $ID ($MODE)"
if [[ $ORIGIN == git ]]; then
    echo "   source : $SRC_GIT @ $SRC_COMMIT ($SRC_SPEC, mode $SRC_MODE, Fedora $REL)"
    if [[ -n "$SRC_ARCHIVE" ]]; then echo "   archive : $SRC_ARCHIVE-<version>.tar.gz"; fi
else
    echo "   source : $ORIGIN, $(basename "$LOCAL_FILE") (ne pourra pas aller dans stable)"
fi
START=$(date +%s)

# --- Image Fedora figée par son empreinte : la même pour le VPS et GitHub ---
if [[ $MODE == vps ]]; then
    dig=$(curl -fsSI --max-time 30 \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
        "https://registry.fedoraproject.org/v2/fedora/manifests/$REL" \
        | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:" {print $2}')
    [[ "$dig" =~ ^sha256:[0-9a-f]{64}$ ]] || die "empreinte de l'image Fedora $REL introuvable"
    IMG="registry.fedoraproject.org/fedora@$dig"
fi
echo "   image  : $IMG"

# --- Récupération des sources ---
# Sous-projets (meta.toml, subprojects) : chacun est figé par le commit du paquet, soit
# par le sous-module Git, soit par « revision » dans le wrap Meson. Adresses HTTPS seules.
subproject_source() {  # $1 = dossier ; affiche « <adresse> <commit> »
    python3 -I - "$WORK/src" "$1" <<'EOF'
import sys, re, subprocess, configparser, os
src, p = sys.argv[1], sys.argv[2]
def git(*a):
    return subprocess.run(["git", "-C", src, *a], capture_output=True, text=True).stdout
url = rev = ""
tree = git("ls-tree", "HEAD", "--", p).split()
if len(tree) >= 3 and tree[0] == "160000":              # sous-module Git
    rev = tree[2]
    for line in git("config", "-f", ".gitmodules", "--get-regexp", r"^submodule\..*\.path$").splitlines():
        key, _, path = line.partition(" ")
        if path == p:
            url = git("config", "-f", ".gitmodules", "--get", key[:-len(".path")] + ".url").strip()
elif os.path.isfile(os.path.join(src, p + ".wrap")):    # wrap Meson
    w = configparser.ConfigParser(interpolation=None)
    w.read(os.path.join(src, p + ".wrap"))
    if not w.has_section("wrap-git"):
        sys.exit("%s.wrap : seul « wrap-git » est pris en charge" % p)
    g = w["wrap-git"]
    if g.get("directory", os.path.basename(p)) != os.path.basename(p):
        sys.exit("%s.wrap : directory ne correspond pas au dossier" % p)
    url, rev = g.get("url", ""), g.get("revision", "")
else:
    sys.exit("%s : ni sous-module Git, ni wrap Meson" % p)
if not re.fullmatch(r"[0-9a-f]{40}", rev):
    sys.exit("%s : pas figé par l'empreinte d'un commit (%s)" % (p, rev or "aucune"))
if not re.fullmatch(r"https://[A-Za-z0-9.-]+(/[A-Za-z0-9._-]+)+", url) or ".." in url:
    sys.exit("%s : adresse refusée (%s)" % (p, url))
print(url, rev)
EOF
}

fetch_subprojects() {
    local p info url rev dir top
    top="$(realpath "$WORK/src")"
    for p in "${SRC_SUBPROJECTS[@]}"; do
        info="$(subproject_source "$p")" || die "sous-projet refusé : $p"
        read -r url rev <<< "$info"
        dir="$WORK/src/$p"
        # Pas de lien symbolique dans le chemin : on n'écrit que dans la copie de travail.
        [[ "$(realpath -m "$dir")" == "$top/$p" ]] || die "chemin de sous-projet refusé : $p"
        if [[ -e "$dir" && -n "$(ls -A "$dir")" ]]; then die "sous-projet déjà présent dans Git : $p"; fi
        echo "   sous-projet : $p = $url @ $rev"
        mkdir -p "$dir"
        git -C "$dir" init -q
        git -c protocol.allow=never -c protocol.https.allow=always \
            -C "$dir" fetch -q --depth 1 "$url" "$rev" || die "sous-projet introuvable : $p"
        git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
        [[ "$(git -C "$dir" rev-parse HEAD)" == "$rev" ]] || die "commit inattendu pour $p"
    done
}

case $ORIGIN in
git)    # au commit exact
    git -C "$WORK/src" init -q
    git -C "$WORK/src" fetch -q --depth 1 "$SRC_GIT" "$SRC_COMMIT"
    git -C "$WORK/src" -c advice.detachedHead=false checkout -q FETCH_HEAD
    [[ "$(git -C "$WORK/src" rev-parse HEAD)" == "$SRC_COMMIT" ]] || die "commit inattendu"
    [[ -f "$WORK/src/$SRC_SPEC" ]] || die "spec absent : $SRC_SPEC"
    fetch_subprojects ;;
local)  # archive tar : extraction sûre (pas de chemin absolu, de .., de lien sortant)
    python3 -I - "$LOCAL_FILE" "$WORK/src" <<'EOF' || die "archive refusée"
import sys, tarfile
with tarfile.open(sys.argv[1]) as t:
    if sum(m.size for m in t.getmembers()) > 2 * 1024**3:
        sys.exit("archive trop grosse une fois extraite")
    t.extractall(sys.argv[2], filter="data")
EOF
    specs=("$WORK"/src/*.spec)
    [[ ${#specs[@]} == 1 && -f "${specs[0]}" ]] || die "il faut exactement un .spec à la racine du dossier"
    SRC_SPEC="$(basename "${specs[0]}")" ;;
srpm)
    [[ "$(rpm -qp --qf '%{NAME}' "$LOCAL_FILE" 2>/dev/null)" == "$PKG" ]] || die "le SRPM ne s'appelle pas $PKG"
    [[ "$(rpm -qp --qf '%{SOURCERPM}' "$LOCAL_FILE" 2>/dev/null)" == "(none)" ]] || die "ce n'est pas un SRPM"
    cp "$LOCAL_FILE" "$WORK/out/$PKG.src.rpm" ;;
esac

# Paquets Arrera déjà publiés dans testing, pour les dépendances de compilation entre
# paquets Arrera (signatures vérifiées). Sur le VPS, le conteneur joint Nginx par
# host-gateway (il ne peut pas joindre l'IP publique du VPS).
ARRERA_REPO_URL="https://repos.arrera-software.fr"
HOSTGW=(); [[ $MODE == vps ]] && HOSTGW=(--add-host "repos.arrera-software.fr:host-gateway")

# Étape 1 (avec réseau) : outils, dépendances, et SRPM si $2 = srpm.
prepare() {  # $1 = x86_64|aarch64, $2 = srpm|""
    local arch="$1" srpm="${2:-}" parch cachev=()
    [[ $arch == x86_64 ]] && parch=amd64 || parch=arm64
    if [[ $MODE == vps ]]; then
        local cache="$ARRERA_CACHE/dnf-f$REL-$arch"; mkdir -p "$cache"
        cachev=(-v "$cache:/var/cache/libdnf5:Z")
    fi
    echo "== [$arch] préparation (dépendances)"
    "${PODMAN[@]}" run --name "a-$ID" --arch "$parch" --pull=missing "${HOSTGW[@]}" \
        -v "$WORK/src:/src:ro,Z" -v "$WORK/out:/out:Z" "${cachev[@]}" \
        -e SPEC="$SRC_SPEC" -e MODE="$SRC_MODE" -e VENDOR="$VENDOR" -e SRPM="$srpm" \
        -e REL="$REL" -e URL="$ARRERA_REPO_URL" \
        -e ARCHIVE="$SRC_ARCHIVE" -e SUBS="${SRC_SUBPROJECTS[*]}" \
        "$IMG" bash -euo pipefail -c '
        echo "keepcache=True" >> /etc/dnf/dnf.conf
        printf "%s\n" "[arrera-testing]" "name=Arrera testing" \
            "baseurl=$URL/testing/$REL/\$basearch/" "gpgcheck=1" "repo_gpgcheck=1" \
            "gpgkey=$URL/RPM-GPG-KEY-arrera" "skip_if_unavailable=True" \
            > /etc/yum.repos.d/arrera-testing.repo
        dnf -q -y install rpm-build rpmdevtools rpmlint git-core dnf5-plugins >/dev/null
        if [[ $SRPM == srpm ]]; then
            mkdir -p /tmp/top/SOURCES /tmp/top/SPECS
            cp "/src/$SPEC" /tmp/top/SPECS/
            N=$(rpmspec -q --srpm --qf "%{name}" "/src/$SPEC"); V=$(rpmspec -q --srpm --qf "%{version}" "/src/$SPEC")
            N="${ARCHIVE:-$N}"          # archive partagée par plusieurs .spec
            if [[ $MODE == git-archive && -z $SUBS ]]; then
                git config --global --add safe.directory /src
                git -C /src archive --format=tar.gz --prefix="$N-$V/" -o "/tmp/top/SOURCES/$N-$V.tar.gz" HEAD
            elif [[ $MODE == git-archive ]]; then
                # Dépôt et sous-projets, chacun au commit figé (fichiers suivis par Git seuls).
                git config --global --add safe.directory "*"
                mkdir -p "/tmp/stage/$N-$V"
                git -C /src archive HEAD | tar -x -C "/tmp/stage/$N-$V"
                for p in $SUBS; do
                    mkdir -p "/tmp/stage/$N-$V/$p"
                    git -C "/src/$p" archive HEAD | tar -x -C "/tmp/stage/$N-$V/$p"
                done
                tar -C /tmp/stage --sort=name --owner=0 --group=0 --numeric-owner \
                    -czf "/tmp/top/SOURCES/$N-$V.tar.gz" "$N-$V"
            fi
            if [[ $MODE == local && ! -e "/src/$N-$V.tar.gz" ]]; then
                # Dossier local : même archive que « git archive » (contenu du dossier).
                tar -C /src --transform "s,^\./,$N-$V/," --exclude=./.git -czf "/tmp/top/SOURCES/$N-$V.tar.gz" .
            fi
            cp -n /src/* /tmp/top/SOURCES/ 2>/dev/null || true      # patchs et sources locales
            # spectool ne remplace pas un fichier déjà présent (dossier local)
            if [[ $MODE == spectool || $MODE == local ]]; then spectool -g -C /tmp/top/SOURCES "/tmp/top/SPECS/$(basename "$SPEC")"; fi
            rpmbuild -bs --define "_topdir /tmp/top" --define "vendor $VENDOR" "/tmp/top/SPECS/$(basename "$SPEC")"
            cp /tmp/top/SRPMS/*.src.rpm /out/
        fi
        dnf -q -y builddep /out/*.src.rpm >/dev/null
        dnf clean packages >/dev/null 2>&1 || true
    '
    "${PODMAN[@]}" commit -q "a-$ID" "$TAG-$arch" >/dev/null
    "${PODMAN[@]}" rm -f "a-$ID" >/dev/null
}

# Étape 2 (sans réseau) : compilation dans un tmpfs, puis rpmlint.
build() {  # $1 = x86_64|aarch64
    local arch="$1" parch t0 jobs="" lim=()
    [[ $arch == x86_64 ]] && parch=amd64 || parch=arm64
    t0=$(date +%s)
    if [[ $MODE == vps ]]; then
        lim=(--memory="$MEM" --cpus="$CPUS")
        [[ $arch == aarch64 ]] && { lim=(--memory="$MEM_ARM" --cpus="$CPUS"); jobs="$JOBS_ARM"; }
    fi
    echo "== [$arch] compilation (sans réseau${lim[*]:+, ${lim[*]}})"
    rm -rf "$WORK/out/$arch"; mkdir -p "$WORK/out/$arch"
    # Pas de « set -e » implicite ici : la fonction est appelée dans un « if », où bash
    # l'ignore. Chaque étape est donc vérifiée explicitement.
    if ! "${PODMAN[@]}" run --rm --arch "$parch" --network=none "${lim[@]}" \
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

# ======================================================================
# Mode GitHub Actions : uniquement aarch64, sur une machine ARM native.
# ======================================================================
if [[ $MODE == ci ]]; then
    prepare aarch64 srpm
    build aarch64 || die "échec aarch64"
    cp "$WORK"/out/*.src.rpm "$OUT/"
    mkdir -p "$OUT/aarch64"; cp "$WORK"/out/aarch64/*.rpm "$OUT/aarch64/"
    cp "$WORK"/out/rpmlint-*.log "$LOG/"
    cat > "$OUT/build.json" <<EOF
{"id": "$ID", "package": "$PKG", "fedora": "$REL", "image": "$IMG",
 "git": "$SRC_GIT", "commit": "$SRC_COMMIT", "spec": "$SRC_SPEC",
 "run_id": "${GITHUB_RUN_ID:-local}", "duration_s": $(( $(date +%s) - START ))}
EOF
    echo "== Terminé : $OUT"; find "$OUT" -type f | sort
    exit 0
fi

# ======================================================================
# Mode VPS
# ======================================================================

# aarch64 sur GitHub : lance le workflow, attend, télécharge, vérifie.
# Rien de ce qui vient de GitHub n'est accepté sans attestation valide et sans
# concordance exacte avec la compilation x86_64 du VPS.
GH_TOOLS="localhost/arrera-gh-tools:f$REL"
gh_run() {  # gh dans un conteneur Fedora ; le jeton passe par l'environnement
    GH_TOKEN="$GH_TOKEN_VALUE" podman run --rm -e GH_TOKEN -e GH_PROMPT_DISABLED=1 \
        -v "$WORK/gh:/w:Z" -w /w "$GH_TOOLS" gh "$@"
}

gh_tools_image() {
    if ! podman image exists "$GH_TOOLS" || \
       [[ $(( $(date +%s) - $(date -d "$(podman image inspect -f '{{.Created}}' "$GH_TOOLS" | cut -d. -f1)" +%s) )) -gt 604800 ]]; then
        echo "== Construction de l'image d'outils $GH_TOOLS"
        printf 'FROM registry.fedoraproject.org/fedora:%s\nRUN dnf -y install gh && dnf clean all\n' "$REL" \
            | podman build --pull=newer --arch "$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')" -q -t "$GH_TOOLS" -f - "$WORK/gh" >/dev/null || return 1
    fi
}

arm_github() {
    local tokfile="$HOME/.github-token" t0 rid="" st="" i f n=0
    t0=$(date +%s)
    [[ -f "$tokfile" ]] || { echo "   jeton GitHub absent : $tokfile"; return 1; }
    [[ "$(stat -c %a "$tokfile")" == 600 ]] || { echo "   $tokfile doit être en mode 600"; return 1; }
    GH_TOKEN_VALUE="$(<"$tokfile")"
    mkdir -p "$WORK/gh"
    gh_tools_image || return 1

    echo "== [aarch64] lancement sur GitHub ($GH_REPO, $GH_WORKFLOW)"
    gh_run workflow run "$GH_WORKFLOW" --repo "$GH_REPO" --ref main \
        -f id="$ID" -f package="$PKG" -f fedora="$REL" -f image="$IMG" -f commit="$SRC_COMMIT" || return 1
    for i in $(seq 1 24); do
        sleep 10
        rid=$(gh_run run list --repo "$GH_REPO" --workflow "$GH_WORKFLOW" --event workflow_dispatch \
              --limit 50 --json databaseId,displayTitle \
              --jq ".[] | select(.displayTitle == \"aarch64 $ID\") | .databaseId" | head -1) || true
        [[ "$rid" =~ ^[0-9]+$ ]] && break
    done
    [[ "$rid" =~ ^[0-9]+$ ]] || { echo "   exécution GitHub introuvable"; return 1; }
    echo "   https://github.com/$GH_REPO/actions/runs/$rid"

    local last="" deadline=$(( $(date +%s) + 7*3600 ))
    while :; do
        st=$(gh_run run view "$rid" --repo "$GH_REPO" --json status,conclusion \
             --jq '.status + " " + .conclusion') || st="injoignable"
        [[ "$st" != "$last" ]] && { echo "   $(date +%H:%M:%S) $st"; last="$st"; }
        [[ "$st" == completed* ]] && break
        (( $(date +%s) < deadline )) || { echo "   délai dépassé"; return 1; }
        sleep 60
    done
    [[ "$st" == "completed success" ]] || { echo "   compilation GitHub en échec : $st"; return 1; }

    rm -rf "$WORK/gh/arm"
    gh_run run download "$rid" --repo "$GH_REPO" -n "rpms-$ID" -D /w/arm || return 1

    echo "== [aarch64] vérification de l'attestation de provenance"
    while IFS= read -r -d '' f; do
        gh_run attestation verify "${f#"$WORK/gh/"}" --repo "$GH_REPO" \
            --signer-workflow "$GH_REPO/.github/workflows/$GH_WORKFLOW" \
            --source-ref refs/heads/main --deny-self-hosted-runners >/dev/null \
            || { echo "   attestation invalide : $(basename "$f")"; return 1; }
        n=$((n + 1))
    done < <(find "$WORK/gh/arm" -name '*.rpm' -type f -print0)
    (( n > 0 )) || { echo "   aucun RPM dans l'artefact"; return 1; }
    echo "   $n fichiers attestés par $GH_REPO/.github/workflows/$GH_WORKFLOW sur main"

    check_arm "$WORK/gh/arm" || return 1
    mkdir -p "$LOG/github"; cp -r "$WORK/gh/arm/logs/." "$LOG/github/" 2>/dev/null || true
    cp "$WORK/gh/arm/build.json" "$LOG/github/build.json"
    echo "aarch64-github $(( $(date +%s) - t0 ))" >> "$LOG/durees.txt"
    echo "   durée aarch64 (GitHub, attente comprise) : $(( $(date +%s) - t0 )) s"
}

# Concordance entre la compilation GitHub (dossier $1) et celle du VPS.
check_arm() {
    local d="$1" vsrpm asrpm f a nx na
    echo "== [aarch64] concordance avec la compilation x86_64"
    python3 -I - "$d/build.json" "$ID" "$PKG" "$REL" "$SRC_COMMIT" "$IMG" <<'EOF' || return 1
import sys, json
b = json.load(open(sys.argv[1]))
want = dict(zip(["id", "package", "fedora", "commit", "image"], sys.argv[2:]))
bad = [k for k, v in want.items() if str(b.get(k)) != v]
if bad:
    sys.exit("   build.json de GitHub ne correspond pas : " + ", ".join(bad))
EOF
    vsrpm=$(compgen -G "$WORK/out/*.src.rpm")
    asrpm=$(compgen -G "$d/*.src.rpm") || true
    [[ -n "$asrpm" && $(wc -l <<< "$asrpm") == 1 ]] || { echo "   SRPM GitHub absent ou multiple"; return 1; }
    [[ "$(rpm -qp --qf '%{NEVR}' "$vsrpm")" == "$(rpm -qp --qf '%{NEVR}' "$asrpm")" ]] \
        || { echo "   version différente entre le VPS et GitHub"; return 1; }
    # Mêmes sources : le spec à l'octet près, les archives par leur contenu
    # (la compression peut varier sans que le contenu change).
    rm -rf "$WORK/cmp"; mkdir -p "$WORK/cmp/v" "$WORK/cmp/a"
    (cd "$WORK/cmp/v" && rpm2cpio "$vsrpm" | cpio -idm --quiet --no-absolute-filenames)
    (cd "$WORK/cmp/a" && rpm2cpio "$asrpm" | cpio -idm --quiet --no-absolute-filenames)
    python3 -I - "$WORK/cmp/v" "$WORK/cmp/a" <<'EOF' || return 1
import sys, os, hashlib, tarfile
v, a = sys.argv[1], sys.argv[2]
def files(d):
    return sorted(os.path.relpath(os.path.join(r, f), d) for r, _, fs in os.walk(d) for f in fs)
def h(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()
def tarhash(p):
    s = hashlib.sha256()
    with tarfile.open(p) as t:
        for m in sorted(t.getmembers(), key=lambda m: m.name):
            s.update(repr((m.name, m.type, m.mode, m.linkname)).encode())
            if m.isfile():
                s.update(t.extractfile(m).read())
    return s.hexdigest()
fv, fa = files(v), files(a)
if fv != fa:
    sys.exit("   fichiers source différents : %s / %s" % (fv, fa))
for f in fv:
    pv, pa = os.path.join(v, f), os.path.join(a, f)
    if h(pv) == h(pa):
        continue
    if not f.endswith(".spec") and tarfile.is_tarfile(pv) and tarfile.is_tarfile(pa) \
       and tarhash(pv) == tarhash(pa):
        continue
    sys.exit("   source différente entre le VPS et GitHub : " + f)
print("   sources identiques : " + ", ".join(fv))
EOF
    rm -rf "$WORK/out/aarch64"; mkdir -p "$WORK/out/aarch64"
    for f in "$d"/aarch64/*.rpm; do
        [[ -f "$f" ]] || continue
        a=$(rpm -qp --qf '%{ARCH}' "$f")
        [[ "$(rpm -qp --qf '%{SOURCERPM}' "$f")" == "$(basename "$vsrpm")" ]] \
            || { echo "   $(basename "$f") ne vient pas du même SRPM"; return 1; }
        case "$a" in
            aarch64) cp "$f" "$WORK/out/aarch64/" ;;
            noarch)  ;;                                   # on garde les noarch de x86_64
            *) echo "   architecture inattendue : $(basename "$f") ($a)"; return 1 ;;
        esac
    done
    # Mêmes sous-paquets natifs des deux côtés.
    nx=$(for f in "$WORK"/out/x86_64/*.x86_64.rpm; do rpm -qp --qf '%{NAME}\n' "$f"; done | sort)
    na=$(for f in "$WORK"/out/aarch64/*.aarch64.rpm; do [[ -f "$f" ]] && rpm -qp --qf '%{NAME}\n' "$f"; done | sort)
    [[ -n "$na" && "$nx" == "$na" ]] \
        || { echo "   sous-paquets différents : x86_64=[${nx//$'\n'/ }] aarch64=[${na//$'\n'/ }]"; return 1; }
    echo "   OK : même SRPM, mêmes sources, mêmes sous-paquets"
}

if [[ $ORIGIN == srpm ]]; then prepare x86_64; else prepare x86_64 srpm; fi
if [[ $ORIGIN == local ]]; then
    n=$(rpm -qp --qf '%{NAME}' "$WORK"/out/*.src.rpm)
    [[ "$n" == "$PKG" ]] || die "le .spec s'appelle $n, pas $PKG"
fi
build x86_64 || die "échec x86_64 : voir $LOG/build.log"

# Que des noarch ? Alors pas de compilation ARM.
if ls "$WORK/out/x86_64/"*.rpm | grep -qv '\.noarch\.rpm$'; then
    if [[ $ARRERA_ARM == github ]]; then
        arm_github || die "aarch64 GitHub refusé ou en échec : rien n'est publié.
   Secours (ARM émulé, lent) : ARRERA_ARM=qemu $0 $PKG $REL"
    else
        prepare aarch64
        if ! build aarch64; then
            echo "== [aarch64] échec, nouvelle tentative"
            build aarch64 || die "échec aarch64 (deux tentatives) : voir $LOG/build.log"
        fi
        rm -f "$WORK/out/aarch64/"*.noarch.rpm      # on garde les noarch de x86_64
    fi
    compgen -G "$WORK/out/aarch64/*.aarch64.rpm" >/dev/null \
        || die "aucun RPM aarch64 alors que le paquet est natif : publication refusée"
    NOARCH_ONLY=false
else
    echo "== Uniquement des noarch : pas de compilation aarch64"
    NOARCH_ONLY=true; ARRERA_ARM=none
fi

# --- Contrôle du champ Vendor ---
for f in "$WORK"/out/*.src.rpm "$WORK"/out/*/*.rpm; do
    v=$(rpm -qp --qf '%{VENDOR}' "$f" 2>/dev/null)
    [[ "$v" == "$VENDOR" ]] || die "Vendor incorrect dans $(basename "$f") : '$v'"
done

# --- Dépôt dans la zone d'attente (build.json en dernier : il marque la fin) ---
cp "$WORK"/out/*.src.rpm "$OUT/"
cp "$WORK"/out/x86_64/*.rpm "$OUT/"
compgen -G "$WORK/out/aarch64/*.rpm" >/dev/null && cp "$WORK"/out/aarch64/*.rpm "$OUT/"
cp "$WORK"/out/rpmlint-*.log "$LOG/" 2>/dev/null || true
cat > "$OUT/build.json.tmp" <<EOF
{"id": "$ID", "package": "$PKG", "fedora": "$REL", "origin": "$ORIGIN",
 "git": "$SRC_GIT", "commit": "$SRC_COMMIT", "spec": "$SRC_SPEC", "image": "$IMG",
 "noarch_only": $NOARCH_ONLY, "aarch64_on": "$ARRERA_ARM", "vendor": "$VENDOR",
 "duration_s": $(( $(date +%s) - START ))}
EOF
chmod 640 "$OUT"/*
mv "$OUT/build.json.tmp" "$OUT/build.json"
echo "== Terminé : $OUT"
ls -1 "$OUT"
