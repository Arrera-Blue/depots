#!/bin/bash
# Test de la migration COPR -> repos.arrera-software.fr, avec les règles de Fedora 46.
#
# À lancer EN ROOT dans une VM Arrera Blue 2026 (Fedora 44) qui a encore ses paquets
# COPR, APRÈS avoir pris un instantané : le test met vraiment à jour la machine.
#
#   sudo bash test-migration-vm.sh
#
# Étapes :
#   0. état initial (fournisseurs, versions de dnf5 et rpm, $releasever)
#   1. installation d'arrera-repos depuis testing, clé vérifiée par son empreinte
#   2. Fedora 46 simulée (allow_vendor_change=0) SANS la règle : rien ne doit passer
#      de COPR à Arrera ; ce qu'affiche abpm est noté (observation)
#   3. même chose AVEC la règle : les paquets passent à Arrera, puis mise à jour réelle
#   4. signatures obligatoires (%_pkgverify_level all, règle de Fedora 45)
#   5. abpm refuse de désactiver le dépôt arrera-blue
#   6. informations : paquets restés sur COPR, Centre de contrôle
# Le journal complet est écrit dans /root/test-migration-<date>.log.
set -uo pipefail

[[ $EUID == 0 ]] || { echo "À lancer en root (sudo)."; exit 1; }
LOG="/root/test-migration-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

ARCH="$(uname -m)"
URL="https://repos.arrera-software.fr"
FPR="AB5BF52C18EE93762B71AF7F3D4EE448E3256DB6"
COPR_VENDOR="Fedora Copr - user arrera-software"
RULE=/usr/share/dnf5/vendors.d/50-arrera.conf
SIM=/etc/dnf/libdnf5.conf.d/99-test-f46.conf
OVR=/etc/dnf/repos.override.d/99-test-migration.repo
VERIFY=/etc/rpm/macros.verify
RESULTS=()

ok()    { RESULTS+=("OK     $*"); echo "  -> OK : $*"; }
ko()    { RESULTS+=("ÉCHEC  $*"); echo "  -> ÉCHEC : $*"; }
info()  { RESULTS+=("INFO   $*"); echo "  -> $*"; }
titre() { echo; echo "================ $* ================"; }

VERIFY_EXISTED=false; [[ -e $VERIFY ]] && VERIFY_EXISTED=true
cleanup() {
    rm -f "$SIM" "$OVR"
    [[ -f "$RULE.test-off" ]] && mv -f "$RULE.test-off" "$RULE"
    $VERIFY_EXISTED || rm -f "$VERIFY"
}
trap cleanup EXIT

# Paquets qui passeraient de COPR au dépôt Arrera (colonne « dépôt » de dnf5)
upgrades_from_arrera() {  # affiche la transaction, renvoie le nombre de lignes arrera-testing
    local out
    out="$(dnf5 upgrade --assumeno 2>&1)"
    echo "$out" | sed 's/^/     /' >&2
    grep -cE '[[:space:]]arrera-testing[[:space:]]' <<< "$out" || true
}

titre "0. État initial"
echo "dnf5   : $(rpm -q dnf5 libdnf5 | tr '\n' ' ')"
echo "rpm    : $(rpm -q rpm)"
echo "Fedora : $(rpm -E %fedora)   os-release VERSION_ID : $(. /etc/os-release; echo "$VERSION_ID")"
echo "releasever vu par dnf5 : $(dnf5 --dump-variables 2>/dev/null | sed -n 's/^releasever = //p')"
n_copr=$(rpm -qa --qf '%{VENDOR}\n' | grep -cxF "$COPR_VENDOR" || true)
echo "Paquets installés depuis COPR : $n_copr"
rpm -qa --qf '%{VENDOR}|%{NAME}-%{VERSION}-%{RELEASE}\n' | grep -iE 'copr|^arrera' | sort
[[ -d /usr/share/dnf5/vendors.d ]] && info "vendors.d existe déjà (règles de fournisseur lues par ce dnf5)" \
    || info "vendors.d absent avant arrera-repos"
if (( n_copr == 0 )); then
    ko "aucun paquet COPR : le test de migration n'a pas de sens sur cette machine"
    echo "Arrêt : restaure l'instantané pris AVANT toute migration (paquets encore fournis par COPR), puis relance."
    exit 1
fi

titre "1. Installation d'arrera-repos depuis testing"
tmpkey="$(mktemp)"
if curl -fsS "$URL/RPM-GPG-KEY-arrera" -o "$tmpkey" && \
   [[ "$(gpg --show-keys --with-colons "$tmpkey" 2>/dev/null | awk -F: '/^fpr/{print $10; exit}')" == "$FPR" ]]; then
    rpm --import "$tmpkey" && ok "clé importée, empreinte $FPR vérifiée"
else
    ko "clé absente ou empreinte différente de $FPR : arrêt"; exit 1
fi
# La clé vérifiée sert aussi aux métadonnées : /etc/pki/rpm-gpg/RPM-GPG-KEY-arrera
# n'existe qu'une fois arrera-repos installé. skip_if_unavailable=0 : une erreur de
# signature arrête DNF au lieu de faire ignorer le dépôt sans message.
if dnf5 install -y --refresh --repofrompath="arrera-t,$URL/testing/44/$ARCH/" --repo=arrera-t \
        --setopt=arrera-t.gpgcheck=1 --setopt=arrera-t.repo_gpgcheck=1 \
        --setopt=arrera-t.skip_if_unavailable=0 \
        --setopt="arrera-t.gpgkey=file://$tmpkey" arrera-repos; then
    ok "arrera-repos installé : $(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}, fournisseur %{VENDOR}' arrera-repos)"
else
    ko "installation d'arrera-repos impossible (détail : grep -i signature /var/log/dnf5.log) : arrêt"
    rm -f "$tmpkey"; exit 1
fi
rm -f "$tmpkey"
for f in /etc/yum.repos.d/arrera.repo /etc/pki/rpm-gpg/RPM-GPG-KEY-arrera "$RULE"; do
    [[ -s $f ]] && ok "présent : $f" || ko "absent : $f"
done
grep -qE '^gpgcheck=0|^repo_gpgcheck=0' /etc/yum.repos.d/arrera.repo && ko "arrera.repo désactive une vérification de signature" \
    || ok "arrera.repo : gpgcheck et repo_gpgcheck partout"
# -y : DNF importe la clé pour chaque dépôt à sa première utilisation (sinon il pose une
# question, invisible ici). La clé est celle d'arrera-repos, empreinte vérifiée plus haut.
if dnf5 makecache -y --refresh --repo=arrera-blue >/dev/null 2>&1; then
    ok "canal stable joignable (arrera-blue)"
else
    ko "canal stable injoignable : lancer « repo-meta.sh stable 44 --init » sur le VPS AVANT toute livraison"
    echo "   Pour continuer le test, arrera-blue est désactivé temporairement."
    mkdir -p "$(dirname "$OVR")"
    printf '[arrera-blue]\nenabled=0\n\n' > "$OVR"
fi
# Le test utilise testing (stable est encore vide)
mkdir -p "$(dirname "$OVR")"
printf '[arrera-testing]\nenabled=1\n' >> "$OVR"
# Clé importée pour arrera-testing maintenant : plus tard, --assumeno la refuserait et
# DNF ignorerait le dépôt, ce qui fausserait l'étape 2.
if dnf5 makecache -y --refresh --repo=arrera-testing; then ok "arrera-testing chargé, signature des métadonnées vérifiée"
else ko "arrera-testing ne se charge pas : arrêt"; exit 1; fi

titre "2. Fedora 46 simulée, SANS la règle de fournisseur"
mkdir -p "$(dirname "$SIM")"
printf '[main]\nallow_vendor_change=0\n' > "$SIM"
mv "$RULE" "$RULE.test-off"
n=$(upgrades_from_arrera)
(( n == 0 )) && ok "sans règle, aucun paquet ne passe de COPR à Arrera (blocage de Fedora 46 reproduit)" \
    || ko "sans règle, $n paquet(s) passeraient quand même : la simulation ne bloque pas"
echo "--- Observation : ce qu'affiche abpm quand c'est bloqué ---"
abpm check --dnf 2>&1 | sed 's/^/     /'
info "abpm check (blocage) : lire le bloc « Observation » ci-dessus dans le journal"

titre "3. Fedora 46 simulée, AVEC la règle de fournisseur"
mv "$RULE.test-off" "$RULE"
n=$(upgrades_from_arrera)
(( n > 0 )) && ok "avec la règle, $n paquet(s) passent de COPR à Arrera" \
    || ko "avec la règle, aucun paquet ne passe : règle non appliquée"
echo "--- Mise à jour réelle ---"
if dnf5 upgrade -y; then ok "dnf5 upgrade réussi"; else ko "dnf5 upgrade en échec"; fi
echo "--- Observation : abpm après la mise à jour ---"
abpm check --dnf 2>&1 | sed 's/^/     /'

titre "4. Signatures obligatoires (règle de Fedora 45)"
mkdir -p "$(dirname "$VERIFY")"
echo '%_pkgverify_level all' > "$VERIFY"
if dnf5 reinstall -y arrera-wallpapers; then ok "paquet Arrera signé réinstallé avec %_pkgverify_level all"
else ko "réinstallation refusée avec %_pkgverify_level all"; fi

titre "5. Protection du dépôt par abpm"
if abpm repo disable arrera-blue; then ko "abpm a désactivé arrera-blue (à réactiver : sudo abpm repo enable arrera-blue)"
else ok "abpm refuse de désactiver arrera-blue"; fi

titre "6. Informations"
left=$(rpm -qa --qf '%{VENDOR}|%{NAME}\n' | grep -F "$COPR_VENDOR|" | cut -d'|' -f2 | sort | tr '\n' ' ')
info "encore sur COPR : ${left:-aucun} (attendus : jclic, arrera-branding, et les paquets pas encore migrés)"
for p in gnome-control-center arrera-gnome-control-center arrera-education-control-center; do
    rpm -q "$p" >/dev/null 2>&1 && info "$p : $(rpm -q --qf '%{EPOCH}:%{VERSION}-%{RELEASE}, %{VENDOR}' "$p")"
done
info "Obsoletes entre fournisseurs (paquet Fedora remplacé par un paquet Arrera) : à tester sur une installation neuve"

titre "Résumé"
printf '%s\n' "${RESULTS[@]}"
echo; echo "Journal complet : $LOG"
grep -q '^ÉCHEC' <(printf '%s\n' "${RESULTS[@]}") && exit 1 || exit 0
