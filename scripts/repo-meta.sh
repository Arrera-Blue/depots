#!/bin/bash
# Régénère les métadonnées signées d'un canal, de façon atomique. Compte "signer".
#
#   repo-meta.sh <testing|stable> <44|46> [--locked] [--init]
#
# Pour chaque dépôt (x86_64, aarch64, source, debug/x86_64, debug/aarch64) :
#   1. createrepo_c + signature de repomd.xml dans un conteneur sans réseau ;
#   2. le jeu de métadonnées est écrit dans .meta/<horodatage>/, avec des liens vers les
#      fichiers du jeu précédent (un client qui a lu l'ancien repomd.xml trouve encore
#      les fichiers qu'il annonce) ;
#   3. "repodata" est un lien symbolique, remplacé par un seul rename() : un client voit
#      l'ancien jeu complet ou le nouveau jeu complet, jamais un mélange.
# --locked : l'appelant détient déjà le verrou du dépôt.
# --init   : crée les dossiers absents, pour publier un canal vide mais signé (un client
#            qui active le canal doit trouver des métadonnées, même sans paquet).
set -euo pipefail
source "$(dirname "$(realpath "$0")")/signer-lib.sh"

CH="${1:-}"; REL="${2:-}"
[[ "$CH" =~ ^(testing|stable)$ ]] || die "canal invalide"
[[ "$REL" =~ ^(44|46)$ ]] || die "version invalide"
LOCKED=false; INIT=false
for a in "${@:3}"; do
    case "$a" in
        --locked) LOCKED=true ;;
        --init)   INIT=true ;;
        *) die "option inconnue : $a" ;;
    esac
done
$LOCKED || repo_lock
load_key

WORK="$(mktemp -d "${HOME}/meta.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
tools_image "$REL" "$WORK"

for sub in x86_64 aarch64 source debug/x86_64 debug/aarch64; do
    dir="$ARRERA_REPO/$CH/$REL/$sub"
    if $INIT && [[ ! -d "$dir/Packages" ]]; then
        mkdir -p "$dir/Packages"; chmod u=rwx,go=rx "$dir" "$dir/Packages"
    fi
    [[ -d "$dir/Packages" ]] || continue
    meta="$WORK/meta-${sub//\//-}"; mkdir -p "$meta"
    # Dépôt publié monté en lecture seule SANS réétiquetage SELinux (sinon Nginx ne
    # pourrait plus le lire) : label=disable pour ce seul conteneur, sans réseau.
    podman run --rm --network=none --security-opt label=disable \
        -v "$dir/Packages:/repo/Packages:ro" -v "$meta:/meta" -v "$GNUPGHOME:/gnupg-ro:ro" "${PASS_MOUNT[@]}" \
        --tmpfs /root/.gnupg:rw,mode=700 -e KEY_FPR="$KEY_FPR" -e GPG_PASS="$GPG_PASS" \
        "$TOOLS" bash -euo pipefail -c "$GPG_PREP"'
        createrepo_c -q --outputdir /meta /repo
        gpg --batch --yes $GPG_PASS --local-user "$KEY_FPR" --armor --detach-sign /meta/repodata/repomd.xml
    ' || die "échec createrepo_c pour $CH/$REL/$sub"

    stamp="$(date +%Y%m%d%H%M%S%N)"
    new="$dir/.meta/$stamp"
    mkdir -p "$dir/.meta"
    # cp (et non mv) : les fichiers prennent l'étiquette SELinux du dépôt publié.
    cp -r "$meta/repodata" "$new"
    if [[ -L "$dir/repodata" ]]; then
        old="$(readlink -f "$dir/repodata")"
        for f in "$old"/*; do
            b="$(basename "$f")"
            [[ "$b" == repomd.xml* || -e "$new/$b" ]] && continue
            ln "$f" "$new/$b" 2>/dev/null || cp "$f" "$new/$b"
        done
    fi
    chmod -R u=rwX,go=rX "$new"
    ln -sfn ".meta/$stamp" "$dir/.repodata.tmp"
    if [[ -d "$dir/repodata" && ! -L "$dir/repodata" ]]; then
        # Ancien format (dossier) : conversion unique ; le dossier part dans .meta.
        mv "$dir/repodata" "$dir/.meta/0-ancien"
    fi
    mv -T "$dir/.repodata.tmp" "$dir/repodata"
    # On garde le jeu courant et le précédent.
    ls -1 "$dir/.meta" | sort | head -n -2 | while read -r o; do rm -rf "${dir:?}/.meta/${o:?}"; done
    echo "   métadonnées $CH/$REL/$sub : $(readlink "$dir/repodata")"
done
