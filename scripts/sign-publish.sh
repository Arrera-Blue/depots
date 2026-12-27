#!/bin/bash
# Signe une compilation de la zone d'attente et la publie dans "testing". Compte "signer".
#
#   sign-publish.sh <id-de-compilation>
#
# Ne publie JAMAIS dans "stable" (c'est "promote", réservé au responsable).
# Les paquets -debuginfo / -debugsource vont dans <canal>/<version>/debug/<arch>/.
# Laisse une trace dans $ARRERA_STATE/published/<id>.json (fichiers publiés, origine).
set -euo pipefail
source "$(dirname "$(realpath "$0")")/signer-lib.sh"

ID="${1:-}"
[[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[a-z0-9][a-z0-9._+-]{0,99}-f(44|46)$ ]] || die "identifiant invalide"
SRC="$ARRERA_STAGING/$ID"
[[ -f "$SRC/build.json" ]] || die "compilation introuvable : $ID"
REL="${ID##*-f}"
REC="$ARRERA_STATE/published/$ID.json"
[[ -e "$REC" ]] && die "$ID est déjà publié"

repo_lock
load_key
WORK="$(mktemp -d "${HOME}/sign.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/rpms"
cp "$SRC"/*.rpm "$WORK/rpms/"
cp "$SRC/build.json" "$WORK/build.json"
tools_image "$REL" "$WORK"

# Contrôle avant tout : aucun fichier ne doit déjà exister dans testing.
for f in "$WORK"/rpms/*.rpm; do
    while read -r d; do
        [[ -e "$ARRERA_REPO/testing/$REL/$d/Packages/$(basename "$f")" ]] \
            && die "$(basename "$f") est déjà publié : augmenter Release"
    done < <(rpm_dirs "$f")
done

# --- Signature, dans un conteneur Fedora (RPM 6) sans réseau ---
# La clé est montée en lecture seule puis copiée dans un tmpfs du conteneur.
echo "== Signature de $ID"
podman run --rm --network=none --security-opt label=disable \
    -v "$GNUPGHOME:/gnupg-ro:ro" -v "$WORK:/w" "${PASS_MOUNT[@]}" \
    --tmpfs /root/.gnupg:rw,mode=700 -e KEY_FPR="$KEY_FPR" -e GPG_PASS="$GPG_PASS" \
    "$TOOLS" bash -euo pipefail -c "$GPG_PREP"'
    rpmsign --addsign --define "_openpgp_sign_id $KEY_FPR" --define "_gpg_name $KEY_FPR" \
        --define "_gpg_sign_cmd_extra_args $GPG_PASS" /w/rpms/*.rpm
    gpg --batch --armor --export "$KEY_FPR" > /w/key.asc
    rpmkeys --import /w/key.asc
    rpmkeys -K /w/rpms/*.rpm
' || die "échec de la signature"

# --- Copie dans testing (les fichiers ne sont visibles qu'une fois dans les métadonnées) ---
files=()
for f in "$WORK"/rpms/*.rpm; do
    b="$(basename "$f")"
    while read -r d; do
        dest="$ARRERA_REPO/testing/$REL/$d/Packages"
        mkdir -p "$dest"
        install -m 644 "$f" "$dest/.$b.tmp" && mv "$dest/.$b.tmp" "$dest/$b"   # 644 : lisible par Nginx
        files+=("testing/$REL/$d/Packages/$b")
    done < <(rpm_dirs "$f")
done
install -m 644 "$WORK/key.asc" "$ARRERA_REPO/.RPM-GPG-KEY-arrera.tmp"
mv "$ARRERA_REPO/.RPM-GPG-KEY-arrera.tmp" "$ARRERA_REPO/RPM-GPG-KEY-arrera"

"$(dirname "$(realpath "$0")")/repo-meta.sh" testing "$REL" --locked

# --- Trace de publication ---
python3 -I - "$WORK/build.json" "$REC" "${files[@]}" <<'EOF'
import sys, json, os, time
b = json.load(open(sys.argv[1]))
b.update({"channel": "testing", "published_at": int(time.time()), "files": sys.argv[3:]})
tmp = sys.argv[2] + ".tmp"
with open(tmp, "w") as f:
    json.dump(b, f, indent=1)
os.chmod(tmp, 0o644)
os.rename(tmp, sys.argv[2])
EOF
echo "== Publié dans testing/$REL : $ID (${#files[@]} fichiers)"
