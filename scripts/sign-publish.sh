#!/bin/bash
# Signe une compilation de la zone d'attente et la publie dans "testing".
# À lancer sous le compte "signer".
#
#   sign-publish.sh <id-de-compilation>
#
# Ne publie JAMAIS dans "stable" (voir promote, phase 4).
# Configuration : $ARRERA_SIGN_CONF (par défaut ~/signing.conf) avec KEY_FPR=<empreinte>.
set -euo pipefail

ARRERA_STAGING="${ARRERA_STAGING:-/srv/arrera/staging}"
ARRERA_REPO="${ARRERA_REPO:-/srv/arrera/repo}"
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}"
CONF="${ARRERA_SIGN_CONF:-$HOME/signing.conf}"
# Phrase secrète de la sous-clé (facultative), lisible par "signer" seul. Jamais affichée.
PASSFILE="${ARRERA_SIGN_PASSFILE:-$HOME/.signing-pass}"

die() { echo "ERREUR : $*" >&2; exit 1; }

ID="${1:-}"
[[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[a-z0-9][a-z0-9._+-]{0,99}-f(44|46)$ ]] || die "identifiant invalide"
SRC="$ARRERA_STAGING/$ID"
[[ -f "$SRC/build.json" ]] || die "compilation introuvable : $ID"
REL="${ID##*-f}"

[[ -f "$CONF" ]] || die "configuration de signature absente : $CONF"
KEY_FPR="$(sed -n 's/^KEY_FPR=\([0-9A-F]\{40\}\)$/\1/p' "$CONF")"
[[ -n "$KEY_FPR" ]] || die "KEY_FPR invalide dans $CONF"

PASS_MOUNT=() ; GPG_PASS=""
if [[ -f "$PASSFILE" ]]; then
    [[ "$(stat -c %a "$PASSFILE")" == 600 ]] || die "$PASSFILE doit être en mode 600"
    PASS_MOUNT=(-v "$PASSFILE:/run/signing-pass:ro")
    GPG_PASS="--pinentry-mode loopback --passphrase-file /run/signing-pass"
fi

WORK="$(mktemp -d "${HOME}/sign.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/rpms"
cp "$SRC"/*.rpm "$WORK/rpms/"
cp "$ARRERA_REPO/RPM-GPG-KEY-arrera" "$WORK/key.asc" 2>/dev/null || true

# --- Image d'outils (rpm-sign, createrepo_c, gnupg2), construite avec réseau mais SANS la clé ---
TOOLS="localhost/arrera-signer-tools:f$REL"
if ! podman image exists "$TOOLS" || \
   [[ $(( $(date +%s) - $(date -d "$(podman image inspect -f '{{.Created}}' "$TOOLS" | cut -d. -f1)" +%s) )) -gt 604800 ]]; then
    echo "== Construction de l'image d'outils $TOOLS"
    printf 'FROM registry.fedoraproject.org/fedora:%s\nRUN dnf -y install rpm-sign createrepo_c gnupg2 && dnf clean all\n' "$REL" \
        | podman build --pull=newer -q -t "$TOOLS" -f - "$WORK" >/dev/null || die "image d'outils"
fi

# --- Signature, dans un conteneur Fedora (RPM 6) sans réseau ---
# La clé est montée en lecture seule puis copiée dans un tmpfs du conteneur.
podman run --rm --network=none --security-opt label=disable \
    -v "$GNUPGHOME:/gnupg-ro:ro" -v "$WORK:/w" "${PASS_MOUNT[@]}" \
    --tmpfs /root/.gnupg:rw,mode=700 -e KEY_FPR="$KEY_FPR" -e GPG_PASS="$GPG_PASS" \
    "$TOOLS" bash -euo pipefail -c '
    cp -a /gnupg-ro/. /root/.gnupg/ ; chmod 700 /root/.gnupg
    find /root/.gnupg \( -name "*.lock" -o -name ".#lk*" -o -type s \) -delete   # verrous et sockets de l hôte
    rpmsign --addsign --define "_openpgp_sign_id $KEY_FPR" --define "_gpg_name $KEY_FPR" \
        --define "_gpg_sign_cmd_extra_args $GPG_PASS" /w/rpms/*.rpm
    gpg --batch --armor --export "$KEY_FPR" > /w/key.asc
    rpmkeys --import /w/key.asc
    rpmkeys -K /w/rpms/*.rpm
' || die "échec de la signature"

# --- Copie dans testing ---
publish_rpm() {  # fichier -> dossiers cibles
    local f="$1" b; b="$(basename "$f")"
    case "$b" in
        *.src.rpm)     dirs=(source) ;;
        *.noarch.rpm)  dirs=(x86_64 aarch64) ;;
        *.x86_64.rpm)  dirs=(x86_64) ;;
        *.aarch64.rpm) dirs=(aarch64) ;;
        *) die "architecture inconnue : $b" ;;
    esac
    for d in "${dirs[@]}"; do
        local dest="$ARRERA_REPO/testing/$REL/$d/Packages"
        mkdir -p "$dest"
        [[ -e "$dest/$b" ]] && die "$b est déjà publié : augmenter Release"
        install -m 644 "$f" "$dest/$b.tmp" && mv "$dest/$b.tmp" "$dest/$b"   # 644 : lisible par Nginx
    done
}
for f in "$WORK"/rpms/*.rpm; do publish_rpm "$f"; done
install -m 644 "$WORK/key.asc" "$ARRERA_REPO/RPM-GPG-KEY-arrera"

# --- Métadonnées signées (createrepo_c + repomd.xml.asc), dans un conteneur Fedora ---
for d in x86_64 aarch64 source; do
    dir="$ARRERA_REPO/testing/$REL/$d"
    [[ -d "$dir/Packages" ]] || continue
    meta="$WORK/meta-$d"; mkdir -p "$meta"
    # Le dépôt publié est monté en lecture seule SANS réétiquetage SELinux (sinon Nginx
    # ne pourrait plus le lire) : label=disable pour ce seul conteneur, sans réseau.
    podman run --rm --network=none --security-opt label=disable \
        -v "$dir:/repo:ro" -v "$meta:/meta" -v "$GNUPGHOME:/gnupg-ro:ro" "${PASS_MOUNT[@]}" \
        --tmpfs /root/.gnupg:rw,mode=700 -e KEY_FPR="$KEY_FPR" -e GPG_PASS="$GPG_PASS" \
        "$TOOLS" bash -euo pipefail -c '
        cp -a /gnupg-ro/. /root/.gnupg/ ; chmod 700 /root/.gnupg
        find /root/.gnupg \( -name "*.lock" -o -name ".#lk*" -o -type s \) -delete   # verrous et sockets de l hôte
        createrepo_c -q --outputdir /meta /repo
        gpg --batch --yes $GPG_PASS --local-user "$KEY_FPR" --armor --detach-sign /meta/repodata/repomd.xml
    ' || die "échec createrepo_c pour $d"
    # cp (et non mv) : les fichiers prennent l étiquette SELinux du dépôt publié.
    rm -rf "$dir/.repodata.new" "$dir/.repodata.old"
    cp -r "$meta/repodata" "$dir/.repodata.new"
    chmod -R u=rwX,go=rX "$dir/.repodata.new"
    # Bascule : deux renommages consécutifs (publication pleinement atomique en phase 4).
    [[ -d "$dir/repodata" ]] && mv "$dir/repodata" "$dir/.repodata.old"
    mv "$dir/.repodata.new" "$dir/repodata"
    rm -rf "$dir/.repodata.old"
done

echo "== Publié dans testing/$REL : $ID"
