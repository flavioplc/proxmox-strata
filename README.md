# Proxmox VE — Strata LXC

Script de création d'un conteneur LXC **[Strata](https://github.com/Niko1221/Strata)** pour Proxmox VE, écrit sur le
modèle des [Proxmox VE Helper-Scripts](https://github.com/community-scripts/ProxmoxVE). Strata est un serveur LLM local
qui répartit les modèles MoE entre la VRAM et la RAM. La collection communautaire n'a pas de script pour lui.

Réglages par défaut pensés pour une **Tesla P4 (8 Go, Pascal)** avec 24 Go de RAM :

- Ubuntu 24.04, LXC **non privilégié**, 4 vCPU, 24 Go de RAM, 60 Go de disque
- GPU NVIDIA partagé avec l'hôte et les autres LXC (pas de passthrough PCIe)
- modèle **Qwen4-35B-A3B Compact**, contexte de 32k
- moteur CUDA 12 choisi automatiquement par Strata pour les cartes Pascal (support **expérimental**)
- modèle déchargé après 15 minutes sans requête, pour libérer la VRAM et la RAM
- RAM du moteur plafonnée d'après la taille du conteneur, pour éviter qu'il soit tué faute de mémoire
- service systemd `strata` lancé sous un utilisateur dédié, sans droits root
- API compatible OpenAI et Anthropic sur le port 8080, protégée par une clé

## Contenu

| Fichier | Rôle |
|---|---|
| `ct/strata.sh` | Exécuté sur l'hôte Proxmox : vérifie l'hôte, crée le LXC et gère les mises à jour |
| `install/strata-install.sh` | Exécuté dans le LXC : pilotes, Strata, moteur, configuration et service |

## Prérequis

- Proxmox VE 8.4 ou 9.x, processeur avec AVX2
- **Pilote NVIDIA 575.51 ou plus récent** chargé sur l'hôte. Pour une carte Pascal, prendre la série **580**, la
  dernière qui la prend en charge.
- 24 Go de RAM réellement disponibles et un stockage SSD

> **Avant de changer le pilote de l'hôte :** les LXC qui utilisent déjà le GPU (Jellyfin par exemple) doivent avoir
> des bibliothèques NVIDIA de la même version que l'hôte. Il faut donc les mettre à jour en même temps, sinon leur
> transcodage matériel s'arrête.

## Installation

Dans le shell de l'hôte Proxmox :

```bash
export COMMUNITY_SCRIPTS_URL=https://raw.githubusercontent.com/flavioplc/proxmox-strata/main
bash -c "$(curl -fsSL "$COMMUNITY_SCRIPTS_URL/ct/strata.sh")"
```

Le script vérifie le processeur, le pilote et la RAM disponible, puis demande la version du modèle, la taille du
contexte et la clé d'API (générée si le champ reste vide).

À la fin, le conteneur redémarre une fois, puis télécharge un second moteur (environ 1,3 Go) et le modèle (environ
27 Go). Pour suivre :

```bash
pct exec <CTID> -- journalctl -u strata -f
```

Afficher la clé d'API :

```bash
pct exec <CTID> -- grep ^API_KEY /etc/strata/strata.env
```

### Installation sans questions

| Variable | Défaut | Description |
|---|---|---|
| `var_strata_family` | `qwen4-35b-a3b` | Famille de modèle |
| `var_strata_model` | `compact` | Version du modèle : `compact` ou `balanced` (voir les mesures) |
| `var_strata_context` | `32k` | Taille du contexte |
| `var_strata_api_key` | générée | 16 caractères ou plus : lettres, chiffres, `.`, `_`, `-` |
| `var_strata_force` | `no` | `yes` : continuer même si l'hôte a moins de RAM disponible que demandé |
| `var_cpu` / `var_ram` / `var_disk` | `4` / `24576` / `60` | Ressources du conteneur |

## Utilisation

- Adresse pour Open WebUI ou OpenCode : `http://<IP>:8080/v1`, avec la clé d'API
- Configuration prête à copier pour OpenCode, dans le conteneur : `strata connect opencode`
- Moniteur en direct, dans le conteneur : `strata monitor`

Test rapide :

```bash
curl -H "Authorization: Bearer <clé>" http://<IP>:8080/v1/models
```

## Configuration

Les réglages sont dans `/etc/strata/strata.env`. Après une modification : `systemctl restart strata`.

Pour vérifier ce qu'un autre modèle demanderait, sans rien télécharger :

```bash
strata launch --plan --family qwen4-35b-a3b --model ud-iq4_xs --context 32k --vision off
```

### Plafonds de RAM

Dans un LXC, le moteur de Strata peut compter la RAM libre de l'hôte au lieu de celle du conteneur
([issue 9759](https://github.com/Niko1221/Strata/issues/9759)). Il réserve alors trop de mémoire et le noyau le tue
(`oom-kill`), ou il s'arrête au chargement avec `Q4S page-locked tier: … handed back before it is sized`.

Le service lui donne donc deux plafonds, recalculés à chaque démarrage d'après la RAM du conteneur :

| Variable de `strata.env` | Valeur si vide | Rôle |
|---|---|---|
| `STRATA_MEMORY_LIMIT_MIB` | toute la RAM du conteneur | Mémoire totale que le moteur s'autorise |
| `STRATA_Q4S_PCIE_TIER_MIB` | un tiers de la RAM, entre 4096 et 16384 | Experts verrouillés en RAM pour le GPU |

Avec 24 Go, cela donne 8 Go d'experts verrouillés. Un plafond plus haut accélère la génération mais rapproche de la
limite : monter par paliers de 2 Go et redescendre au premier `oom-kill`. Les valeurs retenues s'affichent au
démarrage dans `journalctl -u strata` (ligne `RAM caps`).

### Déchargement automatique

Après 15 minutes sans requête, le modèle quitte la VRAM et la RAM. La requête suivante le recharge, ce qui prend
environ 20 secondes sur une P4. Pour changer ce délai, modifier la valeur (en secondes) dans `strata.env` :

```
EXTRA_ARGS=--set idle-unload=900
```

Laisser `EXTRA_ARGS=` vide pour garder le modèle chargé en permanence. Pour tout libérer immédiatement :
`systemctl stop strata`.

## Mesures sur une Tesla P4

### Balanced, 19 décembre 2026

LXC de 24 Go, moteur 0.1.84, contexte de 32k, 11 requêtes envoyées par OpenCode (environ 7 200 tokens lus et 290
écrits par requête, 53 % du prompt réutilisé d'une requête à l'autre). Carte bridée par sa température (88 °C) une
bonne partie du temps.

| Mesure | Moyenne | Min – max |
|---|---|---|
| Génération | 16,3 tokens/s | 15,5 – 17,6 |
| Lecture du prompt | 150 tokens/s | 27 – 171 |

Le 16 décembre, avec le moteur 0.1.81 et 8 Go d'experts verrouillés, la génération plafonnait à 10,1 tokens/s.

### Compact, 15 décembre 2026

Relevées le 15 décembre 2026 dans le moniteur de Strata : processeur 4 cœurs / 8 threads, PCIe Gen3 x16, Qwen4-35B-A3B
Compact, contexte de 32k, moteur 0.1.79. Ce sont quelques requêtes courtes, pas un banc d'essai complet.

| Mesure | Valeur |
|---|---|
| Génération | 19,1 à 20,3 tokens/s |
| Lecture du prompt (24 à 169 tokens) | 38 à 93 tokens/s |
| Experts trouvés en VRAM | 87 à 92 % |
| VRAM occupée | 7,5 Go sur 8 |
| Premier chargement du modèle | 21 s |
| Carte au repos, modèle chargé | 25 W, 74 °C |

La P4 n'a pas de ventilateur. Pendant une longue réponse, comparer sa température au seuil « Slowdown » :

```bash
nvidia-smi -q -d TEMPERATURE,PERFORMANCE
```

## Mise à jour

Relance les deux commandes d'installation, mais **depuis la console du conteneur** : le script passe alors en mode
mise à jour. Les modèles et les réglages sont conservés, et un moteur qui ne démarre pas n'est pas adopté.

Après la mise à jour, le script convertit une fois pour le moteur principal les versions de Qwen4 installées pour
l'ancien second moteur (`strata models move-to-main`). Sans cela, depuis Strata 0.2.32, elles ne démarrent plus et le
journal affiche « needs a newer engine than the one installed ». Rien n'est retéléchargé, et une version déjà convertie
est ignorée. Pour le faire à la main :

```bash
systemctl stop strata
strata models move-to-main qwen4-35b-a3b-balanced
systemctl start strata
```

Strata publie souvent de nouvelles versions : fais un snapshot du conteneur avant. Retour au moteur précédent :
`strata components rollback`.

## Limites

- **Validé sur une seule machine** (Proxmox VE et Tesla P4) : création du LXC, téléchargement, chargement et génération
  de texte, avec Compact puis Balanced. La mise à jour et la conversion ont été faites à la main sur cette machine ;
  le mode mise à jour du script n'a été testé qu'en simulation, et la stabilité dans la durée reste à confirmer.
- **Pascal est expérimental dans Strata.** Un [plantage intermittent](https://github.com/Niko1221/Strata/issues/8210)
  est signalé sur GTX 1080 Ti avec ce modèle.
- **GPU partagé :** modèle chargé, Strata occupe presque toute la VRAM. Un transcodage Jellyfin simultané peut échouer
  ou ralentir (non testé). Le déchargement automatique limite le problème sans le supprimer.
- **Réseau :** l'API est en HTTP simple. Ne l'expose pas sur Internet : reste sur un VLAN interne ou passe par un VPN.
- **Pourquoi Ubuntu et pas Debian :** le dépôt NVIDIA pour Debian fournit un paquet `nvidia-smi` vide, or Strata s'en
  sert pour reconnaître la carte.

## Dépannage

| Symptôme | Vérification |
|---|---|
| « No engine matches this GPU » | `nvidia-smi` dans le conteneur ; même version de pilote que l'hôte |
| Le service redémarre en boucle | `journalctl -u strata -n 100` |
| L'hôte manque de RAM | réduire `CONTEXT`, ou arrêter le service quand il ne sert pas |
| `oom-kill`, ou « page-locked tier … handed back » | baisser `STRATA_Q4S_PCIE_TIER_MIB` (voir Plafonds de RAM) |
| « needs a newer engine than the one installed » | `strata models move-to-main <modèle>` (voir Mise à jour) |
| Recherche web MCP : « No results » avec DuckDuckGo | DuckDuckGo bloque les robots : passer à SearXNG (ci-dessous) |

## Recherche web avec SearXNG

DuckDuckGo finit par refuser les requêtes du serveur MCP. Une instance SearXNG locale est plus fiable :

1. Créer un LXC avec le script SearXNG des community-scripts, depuis l'hôte :

   ```bash
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/searxng.sh)"
   ```

   Il active la sortie JSON et écoute sur le port 8888. Il coupe aussi le limiteur de requêtes :
   ne pas l'exposer sur Internet.
2. Dans le conteneur Strata, installer Node.js 22 et le serveur MCP :

   ```bash
   curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && apt install -y nodejs && npm install -g mcp-searxng
   ```

3. Déclarer le serveur dans le fichier de réglages du modèle,
   `/opt/strata/.local/share/strata/install/strata-<famille>-<version>.json`, avec le chemin complet de la commande
   (`npm prefix -g` + `/bin/mcp-searxng`), puis `systemctl restart strata` :

   ```json
   "mcp_servers": {
     "searxng": {
       "command": "/usr/bin/mcp-searxng",
       "env": { "SEARXNG_URL": "http://<IP de SearXNG>:8888" }
     }
   }
   ```

Ces réglages sont propres à chaque version du modèle : les recopier en passant de Compact à Balanced.

## Licence

MIT, comme les [Proxmox VE Helper-Scripts](https://github.com/community-scripts/ProxmoxVE) dont ce script reprend la
structure. Strata et les modèles ont leurs propres licences.
