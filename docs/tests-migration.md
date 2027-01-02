# Tester la migration COPR → repos.arrera-software.fr

Script : [`scripts/test-migration-vm.sh`](../scripts/test-migration-vm.sh). Il simule les
règles de Fedora 46 sur une Arrera Blue 2026 (Fedora 44) et vérifie que les paquets COPR
passent au dépôt Arrera.

## Avant le test

1. Les paquets, dont `arrera-repos`, sont dans **testing** (`meta.toml` fusionnés dans
   `main`, compilations terminées : `arrera-repo status`).
2. Le canal stable existe, même vide. Sur le VPS, compte `signer` :
   `repo-meta.sh stable 44 --init`. Sinon, le test le signale en échec, puis continue
   avec testing seul.
3. Une VM Arrera Blue 2026 **avec ses paquets COPR**, et un **instantané** : le test met
   vraiment la machine à jour.

## Lancer

```bash
curl -fsSO https://raw.githubusercontent.com/Arrera-Blue/depots/main/scripts/test-migration-vm.sh
less test-migration-vm.sh          # relire avant de lancer en root
sudo bash test-migration-vm.sh
```

Le résumé s'affiche à la fin, et le journal complet est écrit dans
`/root/test-migration-<date>.log`. Code de sortie 1 si une vérification échoue.

## Ce qui est vérifié

| Étape | Attendu |
|---|---|
| Clé | empreinte `AB5BF52C18EE93762B71AF7F3D4EE448E3256DB6` avant import |
| `arrera-repos` | s'installe depuis testing, avec ses 3 fichiers et les signatures toujours vérifiées |
| Fedora 46 simulée (`allow_vendor_change=0`) **sans** la règle | aucun paquet ne passe de COPR à Arrera |
| Idem **avec** `50-arrera.conf` | les paquets passent à Arrera, puis `dnf5 upgrade` réussit |
| `%_pkgverify_level all` (Fedora 45) | un paquet Arrera se réinstalle |
| `abpm repo disable arrera-blue` | refusé |

**À lire dans le journal :** les blocs « Observation » montrent ce qu'affiche `abpm check`
quand le changement de fournisseur est bloqué. S'il annonce « à jour » alors que des
paquets sont retenus, il faut compléter `abpm` (voir son `TODO.md`).

**Non couvert :** un paquet Fedora remplacé par un paquet Arrera d'un autre nom
(`Obsoletes`, par exemple le Centre de contrôle). La documentation de DNF5 ne dit pas si
la règle s'y applique : à tester sur une installation neuve de Fedora 46.
