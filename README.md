# Praxis

App macOS native (SwiftUI + SwiftData) qui enregistre et transcrit des cours en direct, en extrait des tâches et un résumé via un LLM (local ou payant), et centralise ces tâches dans un gestionnaire dédié avec découpage en sous-tâches, minuteur de concentration et export vers le vault Obsidian. Anciennement AuTex (prototype Python antérieur, hors de ce dépôt).

Statut : alpha (`0.1.0-alpha.1`), usage personnel.

## Fonctionnalités

- **Enregistrement + transcription en direct** (WhisperKit, deux passes : rapide + raffinement) et **import** d'un fichier audio existant.
- **Résumé roulant + extraction de tâches** pendant l'enregistrement, via un provider payant (Gemini ou Claude, clé dans Réglages) ou le **modèle local Qwen2.5-7B-Instruct-4bit** (aucun coût récurrent). Repli automatique sur le modèle local si aucune clé payante valide n'est configurée.
- **Case à cocher "IA locale (Qwen)"** (section Enregistrement) : décochée, le modèle est déchargé de la mémoire immédiatement et aucune fonction IA locale ne tourne (résumé, extraction, Q&A, sous-tâches) — la transcription continue normalement.
- **Gestionnaire de tâches** (5 types : rendu, révision de fond, révision DS, blocage, anticipation), CRUD complet, import de texte collé, export Markdown vers un fichier du vault.
- **Date obligatoire** : une tâche acceptée a toujours sa propre date (un jalon daté ne suffit pas). Accepter au tri une tâche sans date ouvre sa fiche pour la demander ; la fiche refuse d'enregistrer sans date ; une capture rapide ou un ajout depuis le hub sans date attend dans « À revoir ».
- **Sous-tâches** : ajout manuel (durée éditable, 30 min par défaut) ou proposées par le LLM local ("Découper avec l'IA"), toujours revues avant validation (jamais écrites directement en base).
- **Minuteur de concentration** par sous-tâche, avec visuel d'arbre qui pousse (dessiné nativement, pas d'asset tiers).
- **Bouton "Ouvrir le dossier du cours"** depuis une tâche, pour sauter directement au dossier vault correspondant.
- **Ingestion externe** générique (fichiers déposés dans un dossier de staging) avec dédoublonnage.
- **Vérification de mise à jour** au lancement (GitHub Releases) — voir [Publier une release](#publier-une-release).

## Prérequis

- Xcode récent avec le **Metal Toolchain** installé (`xcodebuild -downloadComponent MetalToolchain` si besoin — nécessaire pour compiler les shaders GPU de MLX).
- [xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

## Mise en route

```sh
xcodegen generate
open Praxis.xcodeproj
```

Le fichier `Praxis.xcodeproj` est généré depuis `project.yml` et n'est **pas** versionné — le régénérer après chaque `git pull` qui touche `project.yml`, après un clone, ou après avoir ajouté un nouveau fichier source.

**Première compilation uniquement** : Xcode va demander de faire confiance au(x) plugin(s) de build de `mlx-swift` (popup "Trust & Enable"). Il faut le faire depuis Xcode.app directement (Cmd+B), pas en ligne de commande — c'est une confirmation de sécurité légitime, à ne jamais contourner.

Le modèle LLM local (Qwen2.5-7B-Instruct-4bit, ~4 Go) se télécharge à la première utilisation réelle (pas à la compilation), dans `~/.cache/huggingface/hub/`.

## Structure

```
Praxis/
  App/           coquille de l'app, sections (Enregistrement, Tâches, Résumés), Réglages,
                 thème, icône barre de menu, vérification de mise à jour
  Audio/         capture micro
  Transcription/ WhisperKit (live + import), raffinement
  AI/            providers résumé (Gemini, Claude) + coordinateur LLM local (Qwen)
  Tasks/         modèle SwiftData (tâches, sous-tâches, sessions de concentration),
                 vues CRUD, export Markdown, scan des imports en attente
  Storage/       chemins du vault, cache de planning de cours
  Resources/     Info.plist, icônes
PraxisSmokeTest/  outil CLI : test rapide de transcription WhisperKit sur un .wav
PraxisLLMBench/   outil CLI : mesure le temps de réponse du modèle local sur un prompt
                  donné, sans passer par l'app — utile pour ajuster prompts/paramètres
                  de génération en quelques secondes au lieu de relancer toute l'app
project.yml       source de vérité du projet Xcode (xcodegen)
```

### Stockage

- Base de données des tâches (SwiftData) : `~/Library/Application Support/Praxis/PraxisTasks.store` — volontairement hors du vault Obsidian.
- Vault Obsidian : `~/Documents/Obsidian` (`VaultPaths.root`) — export manuel des tâches, dossiers de cours, cache de planning.
- Clés API (Gemini/Claude) : Trousseau macOS (Keychain), jamais en clair sur disque.

## steelmountain

Réglages > steelmountain relie Praxis au hub personnel (fsociety, `http://fsociety:8130` via Tailscale). Une seule URL et un seul jeton, rangé dans le Trousseau macOS (jamais dans le dépôt, les journaux ou les UserDefaults), servent aux deux envois. **Praxis reste la source de vérité : le hub ne modifie rien.**

**Synchro du vault** (« Envoyer le dossier 01_IMT ») : envoi à sens unique du dossier `01_IMT` vers `/v1/vault/*`. Les transcriptions ne partent qu'une fois la transcription terminée. Politique d'envoi convenue avec le hub : 3 envois simultanés au plus, départs cadencés sous le quota de 1 200 requêtes/min, un 429 suspend toute la file (`Retry-After` + 0 à 1 s, sinon 2, 4, 8… plafonnés à 60 s), 5 essais puis « à renvoyer » au cycle suivant.

**Instantané des tâches** (« Envoyer mes tâches ») : `PUT /v1/praxis/snapshot` avec `Authorization: Bearer`, `Content-Type: application/json` et `X-Snapshot-Sha256` (SHA-256 du corps). Toutes les tâches partent à chaque fois, archivées et rejetées comprises : pas de file, seul le dernier état voyage.

Déclencheurs : 10 s après le premier enregistrement d'un contexte SwiftData (vues, triage, serveur MCP, suppressions comprises), au lancement, toutes les heures, et « Synchroniser maintenant ». Un état identique au dernier accepté n'est pas renvoyé (empreinte = SHA-256 de l'instantané sans `generated_at`), sauf par le battement horaire.

Erreurs : réseau, 408, 429 et 5xx sont réessayés (`Retry-After`, sinon 2, 4, 8… plafonnés à 60 s, plus 0 à 1 s), et le retour du réseau relance l'envoi. 401 arrête tout jusqu'au changement de jeton. 403 et 404 (« accès aux tâches pas encore activé sur steelmountain », jeton sans le scope `tasks:ecole` ou route absente) ne sont redemandés qu'au battement horaire et au lancement. Les autres refus attendent le prochain changement.

**Relevé du hub** (« Recevoir les tâches du hub », activé par défaut, actif seulement avec « Envoyer mes tâches ») : `GET /v1/praxis/inbox`, même URL et même jeton. Au lancement, puis toutes les 90 s tant que l'app est ouverte (rien pendant la veille, un seul relevé à la fois), et avant l'instantané sur « Synchroniser maintenant ». ⌥ + clic sur ce bouton (comme le tout premier relevé d'une installation) ajoute `?include_claimed=true` pour tout re-télécharger. Après un relevé qui a servi quelque chose, Praxis sauvegarde puis envoie l'instantané sans attendre : c'est l'accusé de réception (le hub re-sert sous 24 h ce qui n'a pas été confirmé, d'où un traitement idempotent). Erreurs : réseau, 429 et 5xx silencieux, relevés espacés jusqu'à 15 min si les échecs s'enchaînent ; 401 arrête tout jusqu'au changement de jeton ; 403 et 404 seulement au lancement et toutes les heures.

- `items`, propositions tirées des enregistrements : toujours dans « À revoir » (badge « hub », filtre « Venues du hub », citation, séance, bouton « Écouter », sous-tâches suggérées à ajouter une à une). Même `id` reçu plusieurs fois : une seule tâche ; une révision plus haute met à jour la tâche tant qu'elle est à revoir. Anti-doublon avec les tâches du même cours, ouvertes ou closes depuis 60 jours : titres normalisés égaux ou Jaccard sur les mots ≥ 0,6, et échéances à ± 3 jours ou absentes ; un doublon n'est pas créé et part dans `rejected_hub_actions` (`reason: "doublon"`). `cancel` retire une proposition encore à revoir (sans motif) ; acceptée, la tâche affiche « Annulée dans le hub » avec « Supprimer » ou « Garder » (`extra.hub_cancel_kept`).
- `ops`, mes gestes sur la page Todo École : appliqués sans revue, dans l'ordre. `create` crée directement dans « À faire » s'il porte une date, dans « À revoir » sinon (`origin` brute `hub_todo`, exportée `manual`, `hub_op_id` posé, sans anti-doublon). `complete` termine comme le bouton de Praxis ; `delete` envoie à la Corbeille. Praxis fait foi : si la tâche a été modifiée après `base_updated_at` (+ 1 s), rien n'est appliqué et `hub_ops` dit « tâche modifiée dans Praxis entre-temps » ; un `complete` sur une tâche introuvable est refusé (« tâche supprimée dans Praxis »), un `delete` sur une tâche introuvable est considéré fait. Une opération visant une tâche dont la fiche est ouverte attend sa fermeture.
- L'état du relevé (résultats des opérations 7 jours / 500 au plus, doublons 90 jours, propositions retirées) est dans `~/Library/Application Support/Praxis/HubSync/inbox.json`.

**Corbeille** : tout « Supprimer » de Praxis, et chaque `delete` venu du hub (avec un toast « Supprimée depuis le hub — Annuler » de 10 s), met la tâche à la Corbeille de la barre latérale : « Restaurer », « Vider la corbeille », purge automatique après 30 jours. Une tâche à la corbeille n'apparaît dans aucune liste ni dans l'instantané (pour le hub, absente = supprimée) ; restaurée, elle revient avec un `updated_at` neuf.

### Format de l'instantané (contrat, `schema: 1`)

Clés triées, `/` non échappés, nulls explicites. Instants en ISO 8601 avec le décalage du fuseau (`2026-12-06T14:03:00+01:00`), jours en `AAAA-MM-JJ`. Tâches triées par `id`.

```json
{
  "schema": 1,
  "generated_at": "…",
  "app_version": "0.4.10",
  "tasks": [{
    "id": "UUID",
    "title": "…",
    "type": "rendu | revisionDS | revisionFond | blocage | anticipation",
    "status": "todo | review | done | rejected",
    "course": { "vault_dir": "01_IMT/2A/INP/Automatique", "name": "Automatique" },
    "due": "AAAA-MM-JJ", "due_at": null,
    "hub_op_id": null,
    "notes": "…",
    "origin": "manual | recording | mcp | import | hub",
    "hub_action_id": null, "hub_revision": null,
    "created_at": "…", "updated_at": "…", "accepted_at": "…", "completed_at": null,
    "subtasks": [{ "id": "UUID", "title": "…", "duration_min": 30, "done": false, "order": 1, "scheduled": null }],
    "work_sessions": [{ "start": "…", "end": "…", "calendar_event_id": null, "subtask_id": null }],
    "focus": { "sessions": 2, "minutes": 35, "last_at": "…" },
    "extra": { }
  }],
  "rejected_hub_actions": [{ "hub_action_id": "…", "at": "…", "reason": "…", "duplicate_of": null }],
  "hub_ops": [{ "id": "…", "status": "applied | conflict", "reason": null, "task_id": "UUID", "at": "…" }]
}
```

Correspondances :

- `status` : rejetée → `rejected`, sinon terminée → `done`, sinon à relire → `review`, sinon `todo`. Les booléens bruts restent dans `extra` (`is_done`, `needs_review`, `is_rejected`).
- `origin` : présence d'un `hub_action_id` → `hub` ; `mcp` → `mcp` ; `skill_externe…` → `import` ; `llm_local` ou tâche liée à une transcription → `recording` ; sinon `manual`. La valeur brute est dans `extra.origin_raw`.
- `accepted_at` : date d'acceptation au triage ; une tâche saisie à la main (ni à relire, ni venue du hub) est acceptée à sa création.
- `due_at` : `null` sauf quand le hub a fourni une heure (gardée tant que le jour ne change pas) ; Praxis planifie par jour. `subtasks[].scheduled` : toujours `null` et `work_sessions` vide tant que Praxis ne place pas de séances dans le calendrier.
- `focus.minutes` : durée prévue d'une séance menée à terme, temps écoulé d'une séance arrêtée.
- `rejected_hub_actions` (90 jours) : chaque tâche venue du hub et rejetée, avec le motif saisi au rejet (facultatif) et la tâche dont elle est le doublon (`reject_task` MCP, `duplicateOf`), qui reste aussi dans `tasks` avec `status: "rejected"` ; plus les propositions écartées comme doublons à la réception (`reason: "doublon"`).
- `hub_op_id` : l'opération `create` de la page Todo École qui a créé la tâche. `hub_ops` : résultat des opérations des 7 derniers jours (500 au plus), pour que le hub affiche la vraie raison d'un refus.
- Une tâche à la corbeille n'est pas dans `tasks`.
- `extra` : tout le reste, pour qu'aucune donnée ne se perde (priorité, estimations, date effective, blocage, attente, cours, sous-tâches détaillées, séances de concentration, commentaires, pièces jointes). Les pièces jointes n'y portent que des métadonnées (`id`, `name`, `type` MIME, `size`, `path` relatif au vault, `added_at`), jamais leur contenu : le hub refuse les corps de plus de 5 Mo.

Un test (`testNoModelFieldForgotten`) compare le schéma SwiftData à la liste des champs exportés : un champ ajouté à un modèle sans être exporté le fait échouer.

Chaque tâche s'ouvre dans Praxis par `praxis://task/<id>`, le lien que steelmountain affiche.

## Outils de diagnostic

```sh
# Transcription
.build_or_derived_data/PraxisSmokeTest chemin/vers/fichier.wav

# Latence/qualité du LLM local, indépendamment de l'app GUI
.build_or_derived_data/PraxisLLMBench [maxTokens] "mon prompt de test"
```

Les binaires sont dans `~/Library/Developer/Xcode/DerivedData/Praxis-*/Build/Products/Debug/` après un build de leur scheme respectif (`xcodebuild -scheme PraxisSmokeTest build` / `-scheme PraxisLLMBench build`).

## Publier une release

Praxis n'a pas de compte Apple Developer payant : les builds sont signés en ad-hoc ("Sign to Run Locally"), non notarisés. Au premier lancement d'une nouvelle version téléchargée, macOS/Gatekeeper affichera un avertissement — clic droit → Ouvrir (une seule fois) au lieu d'un double-clic normal.

1. Mettre à jour `MARKETING_VERSION` dans `project.yml` si besoin.
2. `git tag v0.2.0 && git push origin v0.2.0` (le nom du tag doit commencer par `v`).
3. Le workflow `.github/workflows/release.yml` build l'app en Release, zippe le `.app`, et publie une Release GitHub avec le zip en asset.
4. Au prochain lancement, `UpdateCheckCoordinator` interroge l'API GitHub Releases et affiche un badge dans la barre d'outils + un lien de téléchargement dans Réglages si une version plus récente existe. Pas d'installation automatique silencieuse (nécessiterait signature/notarisation) — juste une notification avec lien vers la page de release.

## Licence

Apache 2.0 — voir `LICENSE`.
