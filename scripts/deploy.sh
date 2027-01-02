#!/bin/bash
# Déploie l'automatisation du dépôt Arrera sur le VPS. À lancer en root, depuis une copie
# relue du dépôt Git (jamais automatiquement : le code exécuté par signer ne doit pas
# pouvoir être modifié par builder ni par une compilation).
#
#   sudo scripts/deploy.sh                       scripts, dossiers, comptes, unités systemd
#   sudo scripts/deploy.sh --add-key <build|promote> <machine> <clé.pub>
#   sudo scripts/deploy.sh --remove-key <build|promote> <machine>
#   sudo scripts/deploy.sh --list-keys           clés SSH de arrera-repo, une par machine
# Idempotent. N'active pas les unités : voir la fin du script.
set -euo pipefail
[[ $EUID == 0 ]] || { echo "à lancer en root" >&2; exit 1; }
SRC="$(cd "$(dirname "$0")/.." && pwd)"
LIBEXEC=/usr/local/libexec/arrera
ROOT=/srv/arrera
TAILSCALE_FROM='100.64.0.0/10,fd7a:115c:a1e0::/48'

# ---------------------------------------------------------------- clés SSH
# Une clé par machine et par rôle ; le nom de machine remplace le commentaire de la clé.
keyfile() { echo "/var/lib/arrera/ssh-$1/.ssh/authorized_keys"; }
check_role() { [[ "$1" == build || "$1" == promote ]] || { echo "rôle : build ou promote" >&2; exit 1; }; }
check_machine() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || { echo "nom de machine : a-z 0-9 -" >&2; exit 1; }; }
drop_machine() {   # recopie authorized_keys sans la machine $2 vers $1.tmp
    local f; f="$(keyfile "$1")"
    : > "$f.tmp"; chmod 644 "$f.tmp"
    [[ -f "$f" ]] && awk -v m="$2" '$NF != m' "$f" > "$f.tmp"
    return 0
}
case "${1:-}" in
  --add-key)       # --add-key <build|promote> <machine> <fichier.pub>
    role="${2:-}"; machine="${3:-}"; pub="${4:-}"
    check_role "$role"; check_machine "$machine"
    [[ -f "$pub" ]] || { echo "clé publique absente : $pub" >&2; exit 1; }
    [[ "$(grep -c . "$pub")" == 1 ]] || { echo "$pub : une seule ligne attendue" >&2; exit 1; }
    read -r type b64 _ < "$pub"
    [[ "$type" =~ ^(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa)$ && "$b64" =~ ^[A-Za-z0-9+/=]+$ ]] \
        || { echo "$pub : pas une clé publique SSH" >&2; exit 1; }
    fp="$(ssh-keygen -l -f "$pub" | awk '{print $2}')"
    for other in build promote; do       # une même clé ne doit pas servir aux deux rôles
        f="$(keyfile "$other")"
        [[ -f "$f" ]] && grep -qF " $b64 " "$f" && [[ $other != "$role" ]] \
            && { echo "cette clé sert déjà à arrera-$other : il faut deux clés distinctes" >&2; exit 1; }
    done
    install -d -o root -g root -m 755 "/var/lib/arrera/ssh-$role/.ssh"
    drop_machine "$role" "$machine"
    f="$(keyfile "$role")"
    grep -vF " $b64 " "$f.tmp" > "$f.tmp2" || true; mv "$f.tmp2" "$f.tmp"; chmod 644 "$f.tmp"
    printf 'restrict,from="%s",command="%s/arrera-ops server %s" %s %s %s\n' \
        "$TAILSCALE_FROM" "$LIBEXEC" "$role" "$type" "$b64" "$machine" >> "$f.tmp"
    mv "$f.tmp" "$f"
    echo "arrera-$role : clé de $machine installée ($fp)"
    exit 0 ;;
  --remove-key)    # --remove-key <build|promote> <machine>
    check_role "${2:-}"; check_machine "${3:-}"
    f="$(keyfile "$2")"; [[ -f "$f" ]] || { echo "aucune clé pour arrera-$2" >&2; exit 1; }
    drop_machine "$2" "$3"; mv "$f.tmp" "$f"
    echo "arrera-$2 : clé de $3 retirée"
    exit 0 ;;
  --list-keys)
    for role in build promote; do
        f="$(keyfile "$role")"; [[ -s "$f" ]] || { echo "arrera-$role : aucune clé"; continue; }
        grep -oE '(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa) [A-Za-z0-9+/=]+ [a-z0-9-]+$' "$f" |
        while read -r type b64 machine; do
            echo "arrera-$role  $machine  $(ssh-keygen -l -f <(echo "$type $b64") | awk '{print $2}')"
        done
    done
    exit 0 ;;
esac

# ---------------------------------------------------------------- scripts
install -d -o root -g root -m 755 "$LIBEXEC"
for f in build-package.sh sign-publish.sh repo-meta.sh arrera-ops arrera-ssh-gate; do
    install -o root -g root -m 755 "$SRC/scripts/$f" "$LIBEXEC/$f"     # install : nouvel inode
done
install -o root -g root -m 644 "$SRC/scripts/signer-lib.sh" "$LIBEXEC/signer-lib.sh"
grep -qx "$LIBEXEC/arrera-ssh-gate" /etc/shells || echo "$LIBEXEC/arrera-ssh-gate" >> /etc/shells

# ---------------------------------------------------------------- comptes et groupes
getent group arrera-q >/dev/null || groupadd --system arrera-q
for role in build promote; do
    u="arrera-$role"
    if ! id "$u" >/dev/null 2>&1; then
        useradd --system --home-dir "/var/lib/arrera/ssh-$role" --no-create-home \
            --shell "$LIBEXEC/arrera-ssh-gate" --comment "arrera-repo ($role)" "$u"
    fi
    passwd -l "$u" >/dev/null 2>&1 || true
    install -d -o root -g root -m 755 "/var/lib/arrera/ssh-$role"
done
usermod -aG arrera-q builder
usermod -aG arrera-q arrera-build
# Mot de passe du compte d'envoi des alertes : lisible par les services, pas par les comptes SSH.
getent group arrera-mail >/dev/null || groupadd --system arrera-mail
usermod -aG arrera-mail builder
usermod -aG arrera-mail signer

# ---------------------------------------------------------------- configuration
install -d -o root -g root -m 755 /etc/arrera
if [[ ! -f /etc/arrera/arrera.conf ]]; then
    cat > /etc/arrera/arrera.conf <<'EOF'
# Configuration de l'automatisation du dépôt Arrera (lue par arrera-ops).
default_release = 44
releases = [44]
repo_url = "https://repos.arrera-software.fr"

# Alertes (échec, disque) : e-mail via le serveur mail du VPS, compte d'envoi authentifié
# (port 587, STARTTLS). Le mot de passe est dans smtp_pass_file (640 root:arrera-mail).
mail_to = ""
mail_from = "depot@arrera-software.fr"
smtp_host = "mail.arrera-software.fr"
smtp_port = 587
smtp_user = "depot@arrera-software.fr"
smtp_pass_file = "/etc/arrera/smtp-pass"
disk_alert_percent = 85

# Conservation. purge_apply = false : simulation, rien n'est supprimé.
testing_days = 30
stable_keep = 3
logs_days = 90
purge_apply = false
EOF
    chmod 644 /etc/arrera/arrera.conf
fi
if [[ -f /etc/arrera/smtp-pass ]]; then
    chown root:arrera-mail /etc/arrera/smtp-pass; chmod 640 /etc/arrera/smtp-pass
fi

# ---------------------------------------------------------------- sudo : promote seulement
cat > /etc/sudoers.d/arrera-promote.tmp <<EOF
# arrera-repo promote : le compte arrera-promote lance seulement la promotion, en signer.
Defaults:arrera-promote !requiretty
arrera-promote ALL=(signer) NOPASSWD: $LIBEXEC/arrera-ops promote *
EOF
chmod 440 /etc/sudoers.d/arrera-promote.tmp
visudo -cqf /etc/sudoers.d/arrera-promote.tmp
mv /etc/sudoers.d/arrera-promote.tmp /etc/sudoers.d/arrera-promote

# ---------------------------------------------------------------- dossiers
install -d -o builder -g arrera-q -m 2770 "$ROOT/queue" "$ROOT/queue/incoming" "$ROOT/queue/uploads" "$ROOT/queue/cancel"
install -d -o root -g root -m 755 "$ROOT/state"
install -d -o builder -g builder -m 755 "$ROOT/state/builds" "$ROOT/state/sync"
install -d -o signer -g signer -m 755 "$ROOT/state/published" "$ROOT/state/stable" \
    "$ROOT/state/publish-failed" "$ROOT/state/publish-logs"
# Arborescence publiée : dossiers de version à root, dossiers de dépôt à signer.
for ch in testing stable; do
    for rel in 44 46; do
        install -d -o root -g root -m 755 "$ROOT/repo/$ch/$rel" "$ROOT/repo/$ch/$rel/debug"
        for d in x86_64 aarch64 source debug/x86_64 debug/aarch64; do
            [[ -d "$ROOT/repo/$ch/$rel/$d" ]] || install -d -o signer -g signer -m 755 "$ROOT/repo/$ch/$rel/$d"
        done
    done
done
restorecon -R "$ROOT/repo"
command -v setfacl >/dev/null || dnf -q -y install acl
# Journaux lisibles par arrera-build (arrera-repo logs), y compris les futurs.
setfacl -R -m u:arrera-build:rX "$ROOT/logs"
setfacl -R -d -m u:arrera-build:rX "$ROOT/logs"

# Copie de travail Git de "depots", tenue à jour par arrera-sync (compte builder).
# Seuls packages/*/meta.toml y sont lus : les scripts viennent de $LIBEXEC.
if [[ ! -d "$ROOT/git/depots/.git" ]]; then
    [[ -d "$ROOT/git/depots" ]] && mv "$ROOT/git/depots" "$ROOT/git/depots.manuel-$(date +%Y%m%d%H%M%S)"
    install -d -o builder -g builder -m 755 "$ROOT/git/depots"
    sudo -u builder git clone -q https://github.com/Arrera-Blue/depots.git "$ROOT/git/depots"
fi

# ---------------------------------------------------------------- systemd
BUID=$(id -u builder); SUID=$(id -u signer)
unit() { cat > "/etc/systemd/system/$1"; chmod 644 "/etc/systemd/system/$1"; }

unit arrera-worker.service <<EOF
[Unit]
Description=Arrera : file d'attente des compilations
After=network-online.target user@$BUID.service
Wants=network-online.target

[Service]
User=builder
ExecStart=$LIBEXEC/arrera-ops worker
Restart=always
RestartSec=10
TimeoutStopSec=150

[Install]
WantedBy=multi-user.target
EOF

service_timer() {  # nom compte description OnCalendar commande...
    local name="$1" user="$2" desc="$3" cal="$4"; shift 4
    unit "$name.service" <<EOF
[Unit]
Description=Arrera : $desc
After=network-online.target

[Service]
Type=oneshot
User=$user
ExecStart=$LIBEXEC/arrera-ops $*
EOF
    unit "$name.timer" <<EOF
[Unit]
Description=Arrera : $desc (minuterie)

[Timer]
OnCalendar=$cal
RandomizedDelaySec=20
Persistent=true

[Install]
WantedBy=timers.target
EOF
}
service_timer arrera-sync        builder "suivi de Git"                        "*:0/5"        sync
service_timer arrera-publisher   signer  "signature et publication dans testing" "*:*:00"      publish-pending
service_timer arrera-purge-local builder "nettoyage (journaux, staging, images)" "*-*-* 04:10" purge-local
service_timer arrera-purge-repo  signer  "conservation des paquets"            "*-*-* 04:40"  purge-repo
service_timer arrera-diskcheck   builder "surveillance du disque"              hourly         diskcheck
systemctl daemon-reload

echo "Déployé. Activation :"
echo "  systemctl enable --now arrera-worker.service arrera-sync.timer arrera-publisher.timer \\"
echo "      arrera-purge-local.timer arrera-purge-repo.timer arrera-diskcheck.timer"
