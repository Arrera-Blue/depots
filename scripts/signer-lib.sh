# Fonctions communes aux scripts du compte "signer" (sourcé, jamais exécuté).
# Clé : $ARRERA_SIGN_CONF (par défaut ~/signing.conf) avec KEY_FPR=<empreinte>.
# Phrase secrète de la sous-clé : ~/.signing-pass (mode 600), jamais affichée.

ARRERA_STAGING="${ARRERA_STAGING:-/srv/arrera/staging}"
ARRERA_REPO="${ARRERA_REPO:-/srv/arrera/repo}"
ARRERA_STATE="${ARRERA_STATE:-/srv/arrera/state}"
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}"
CONF="${ARRERA_SIGN_CONF:-$HOME/signing.conf}"
PASSFILE="${ARRERA_SIGN_PASSFILE:-$HOME/.signing-pass}"

die() { echo "ERREUR : $*" >&2; exit 1; }

load_key() {
    [[ -f "$CONF" ]] || die "configuration de signature absente : $CONF"
    KEY_FPR="$(sed -n 's/^KEY_FPR=\([0-9A-F]\{40\}\)$/\1/p' "$CONF")"
    [[ -n "$KEY_FPR" ]] || die "KEY_FPR invalide dans $CONF"
    PASS_MOUNT=() ; GPG_PASS=""
    if [[ -f "$PASSFILE" ]]; then
        [[ "$(stat -c %a "$PASSFILE")" == 600 ]] || die "$PASSFILE doit être en mode 600"
        PASS_MOUNT=(-v "$PASSFILE:/run/signing-pass:ro")
        GPG_PASS="--pinentry-mode loopback --passphrase-file /run/signing-pass"
    fi
}

# Image d'outils (rpm-sign, createrepo_c, gnupg2), construite avec réseau mais SANS la
# clé, reconstruite tous les 7 jours. $1 = version de Fedora, $2 = dossier de contexte.
tools_image() {
    TOOLS="localhost/arrera-signer-tools:f$1"
    if ! podman image exists "$TOOLS" || \
       [[ $(( $(date +%s) - $(date -d "$(podman image inspect -f '{{.Created}}' "$TOOLS" | cut -d. -f1)" +%s) )) -gt 604800 ]]; then
        echo "== Construction de l'image d'outils $TOOLS"
        printf 'FROM registry.fedoraproject.org/fedora:%s\nRUN dnf -y install rpm-sign createrepo_c gnupg2 && dnf clean all\n' "$1" \
            | podman build --pull=newer --arch "$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')" -q -t "$TOOLS" -f - "$2" >/dev/null || die "image d'outils"
    fi
}

# Préambule à placer en tête des scripts lancés dans un conteneur avec la clé :
# copie du trousseau (monté en lecture seule) dans un tmpfs, sans les verrous de l'hôte.
GPG_PREP='cp -a /gnupg-ro/. /root/.gnupg/ ; chmod 700 /root/.gnupg
find /root/.gnupg \( -name "*.lock" -o -name ".#lk*" -o -type s \) -delete'

# Un seul script de signer à la fois touche le dépôt publié.
repo_lock() {
    exec 9>"$HOME/repo.lock"
    flock -w 3600 9 || die "dépôt verrouillé depuis plus d'une heure"
}

# Range un RPM dans son sous-dossier : source, debug/<arch>, ou <arch> (noarch : les deux).
rpm_dirs() {  # $1 = fichier ; écrit les dossiers (relatifs à <canal>/<version>/)
    local b n; b="$(basename "$1")"; n="$(rpm -qp --qf '%{NAME}' "$1" 2>/dev/null)"
    case "$b" in
        *.src.rpm) echo source; return ;;
    esac
    local arch="${b%.rpm}"; arch="${arch##*.}"
    case "$arch" in x86_64|aarch64|noarch) ;; *) die "architecture inconnue : $b" ;; esac
    local pre=""
    [[ "$n" == *-debuginfo || "$n" == *-debugsource ]] && pre="debug/"
    if [[ $arch == noarch ]]; then echo "${pre}x86_64"; echo "${pre}aarch64"; else echo "$pre$arch"; fi
}
