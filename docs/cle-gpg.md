# Clé GPG du dépôt Arrera : création et installation

**À faire par le responsable uniquement.** Aucun agent ne crée, n'exporte ni ne lit la
clé privée (règle de sécurité du projet).

## Principe

| Élément | Où il vit | Rôle |
|---|---|---|
| Clé principale (certification) | **hors ligne**, sur 2 clés USB | identité du dépôt ; sert seulement à créer, prolonger ou révoquer des sous-clés |
| Certificat de révocation | avec la clé principale, + une copie papier ou ailleurs | annuler la clé si elle est perdue ou volée |
| Sous-clé de signature, avec une phrase **réservée au VPS** | VPS, compte `signer` uniquement | signe les RPM et les métadonnées |
| Phrase de la sous-clé | `/var/lib/arrera/signer/.signing-pass` (mode 600) | lue par `sign-publish.sh` |
| Clé publique `RPM-GPG-KEY-arrera` | dépôt publié, paquet `arrera-release` | vérification par les machines |

Si le VPS est compromis, on révoque la sous-clé et on en crée une nouvelle :
l'identité du dépôt (clé principale) ne change pas.

## 0. Sur Mac (macOS)

Un Linux n'est pas nécessaire. Préparation :

```bash
brew install gnupg
```

La phrase secrète sera demandée directement dans le Terminal.

Différences avec les commandes Linux ci-dessous :

- **Formate la clé USB en APFS (chiffré)** avec Utilitaire de disque. Pas d'exFAT ni de
  FAT32 : GnuPG doit créer des fichiers spéciaux (sockets) dans son dossier, ce que ces
  formats ne permettent pas. Le chiffrement protège en plus la clé si la clé USB est perdue.
- Le chemin de la clé USB est `/Volumes/<NOM_DE_LA_CLE>` (et non `/run/media/...`).
- `shred` n'existe pas sur macOS : utilise `rm` à la place.
- N'enregistre jamais la phrase secrète de la clé principale dans le trousseau macOS.

## 1. Sur ton PC : créer la clé

Branche une clé USB et garde tout le trousseau dessus (jamais dans `~/.gnupg`).

```bash
export GNUPGHOME=/run/media/$USER/<CLE_USB>/arrera-gpg   # Mac : /Volumes/<CLE_USB>/arrera-gpg
mkdir -p "$GNUPGHOME" && chmod 700 "$GNUPGHOME"

# Clé principale : certification seulement. Choisis une phrase secrète forte.
gpg --quick-generate-key "Arrera Blue Repository <blue@arrera-software.fr>" rsa4096 cert 10y

FPR=$(gpg --list-keys --with-colons blue@arrera-software.fr | awk -F: '/^fpr/{print $10; exit}')
echo "Empreinte : $FPR"      # à me donner : ce n'est pas un secret

# Sous-clé de signature, valable 3 ans (prolongeable avec la clé principale)
gpg --quick-add-key "$FPR" rsa4096 sign 3y

# Certificat de révocation (créé automatiquement) : vérifie qu'il est là
ls "$GNUPGHOME/openpgp-revocs.d/"

# Clé publique
gpg --armor --export "$FPR" > RPM-GPG-KEY-arrera
```

## 2. Sur ton PC : exporter la sous-clé avec une phrase réservée au VPS

La phrase de la sous-clé sera stockée sur le VPS : elle doit être **différente** de celle de
la clé principale. `gpg --passwd` ne convient pas ici (il bute sur la clé principale, absente
du trousseau temporaire) : on passe directement par l'agent, avec le keygrip de la sous-clé.

```bash
T=$(mktemp -d) && chmod 700 "$T"
gpg --armor --export-secret-subkeys "$FPR" > "$T/sub.asc"     # phrase de la clé principale
gpg --homedir "$T" --batch --import "$T/sub.asc"
GRIP=$(gpg --homedir "$T" -K --with-keygrip --with-colons | awk -F: '$1=="grp"{g=$10} END{print g}')
gpg-connect-agent --homedir "$T" "PASSWD $GRIP" /bye
#   ancienne phrase = celle de la clé principale ; nouvelle = phrase réservée au VPS
gpg --homedir "$T" --armor --export-secret-subkeys "$FPR" > arrera-signing-subkey.asc
gpgconf --homedir "$T" --kill gpg-agent; rm -rf "$T"
```

## 3. Copier vers le VPS (par Tailscale)

Remplace `<IP_VPS>` par l'adresse Tailscale du VPS (`tailscale ip -4` sur le VPS).

```bash
scp arrera-signing-subkey.asc RPM-GPG-KEY-arrera almalinux@<IP_VPS>:/tmp/
shred -u arrera-signing-subkey.asc      # ne garder aucune copie sur le PC (Mac : rm)
```

## 4. Sur le VPS : installer la sous-clé dans le compte `signer`

Remplace `<EMPREINTE>` par la valeur de `$FPR`.

```bash
sudo install -o signer -g signer -m 600 /tmp/arrera-signing-subkey.asc /var/lib/arrera/signer/
shred -u /tmp/arrera-signing-subkey.asc
cd / && sudo -u signer gpg --batch --import /var/lib/arrera/signer/arrera-signing-subkey.asc
sudo -u signer shred -u /var/lib/arrera/signer/arrera-signing-subkey.asc
echo "KEY_FPR=<EMPREINTE>" | sudo -u signer tee /var/lib/arrera/signer/signing.conf
# Phrase réservée au VPS : saisie masquée, jamais affichée ni enregistrée dans l'historique
sudo -u signer bash -c 'umask 077; read -rsp "Phrase VPS de la sous-cle : " P; echo; printf %s "$P" > ~/.signing-pass; unset P'
sudo -u signer gpg -K      # doit afficher "sec#" (principale ABSENTE) et "ssb" (sous-clé)
```

`sec#` confirme que la clé principale n'est pas sur le VPS.

## 5. Sauvegardes hors ligne

- Copie le dossier `arrera-gpg` de la clé USB sur **une deuxième clé USB**, rangée ailleurs.
- Imprime ou recopie le certificat de révocation (`openpgp-revocs.d/<EMPREINTE>.rev`).
- Note la phrase secrète de la clé principale dans ton gestionnaire de mots de passe.

## Opérations futures (toujours par le responsable)

- **Prolonger la sous-clé** avant expiration : `gpg --quick-set-expire <EMPREINTE> 3y '*'`
  avec la clé USB, puis republier la clé publique (dépôt + `arrera-release`).
- **Révoquer la sous-clé** (VPS compromis) : `gpg --edit-key <EMPREINTE>`, `key 1`,
  `revkey`, puis créer une nouvelle sous-clé et refaire les étapes 2 à 4. Sur le VPS, supprimer d'abord l'ancienne sous-clé :
  `sudo -u signer rm ~signer/.gnupg/private-keys-v1.d/<KEYGRIP>.key`.

## Clé en service (27/12/2026)

- Empreinte : `AB5BF52C18EE93762B71AF7F3D4EE448E3256DB6`
- Sous-clé de signature : `7AFD2B062CC20C2649F007E6737536A4E9611AFD`, expire le 26/12/2029
- Keygrip de la sous-clé : `1B9AE7CC70171ED87DFE77FCBC30F98960F2C12A`
