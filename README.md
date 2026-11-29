# skiller

Findet Agent-Skills in Registries, checkt sie lokal aus und macht sie über Symlinks
gruppierbar.

## Modell

```
agentic-workspace/
├── .skiller/
│   ├── config.json              Quellen, Clone-Tiefe
│   ├── lock.json                welcher Skill aus welchem Repo/Commit
│   └── last-search.json         damit `add <nummer>` funktioniert
├── downloads/
│   └── github.com/<owner>/<repo>/      git clone (default --depth 1)
├── installs/
│   └── <name>  →  ../downloads/github.com/<owner>/<repo>/<skill-pfad>
└── skills/
    ├── swiftui/<name>  →  ../../installs/<name>
    ├── ios/<name>      →  ../../installs/<name>      derselbe Skill, zweite Gruppe
    └── ios/swiftui     →  ../swiftui                 Gruppe in Gruppe
```

Drei Ebenen, drei Aufgaben:

- **downloads/** ist ein Cache, den das Tool besitzt. Nicht von Hand editieren — `sync --update`
  macht ein `git reset --hard`.
- **installs/** ist die flache Liste aller verfügbaren Skills. Ein Eintrag ist entweder ein
  Symlink in einen Clone (Herkunft: `git`) oder ein echtes Verzeichnis (Herkunft: `local`,
  via `adopt`).
- **skills/** gehört dir. Beliebig tief verschachtelte Gruppen, jeder Eintrag ein Symlink nach
  `installs/` — oder in eine andere Gruppe. Ein Skill kann in beliebig vielen Gruppen liegen,
  ohne kopiert zu werden.

Alle Symlinks sind relativ — der Workspace lässt sich verschieben oder auf eine andere
Maschine syncen, ohne dass etwas bricht.

## Installation

```sh
swift build -c release
cp .build/release/skiller /usr/local/bin/
```

## Workspace finden

In dieser Reihenfolge: `--workspace <pfad>` → `$AGENTIC_WORKSPACE` → nächstes
Elternverzeichnis mit `.skiller/`.

```sh
export AGENTIC_WORKSPACE=/Volumes/Tools/agentic-workspace
skiller init "$AGENTIC_WORKSPACE"
```

## Kommandos

| Kommando | Wirkung |
|---|---|
| `search <query>` | Sucht in allen Quellen, dedupliziert, nummeriert |
| `index [--refresh]` | Lokalen Registry-Index anzeigen bzw. neu laden |
| `add <ref\|nummer>` | Clone → `installs/`-Link → optional Gruppen-Link → Lockfile |
| `link <gruppe> <name>…` | Skill — oder eine andere Gruppe — in eine Gruppe legen |
| `unlink <gruppe> <name>…` | Aus der Gruppe entfernen, Install bleibt |
| `apply <gruppe>…` | Gruppen flach nach `.claude/skills/` des aktuellen Projekts legen |
| `apply --pin` / `--vendor` | Zusätzlich im Projekt-Manifest `.agents/skills.json` festhalten |
| `install` | Skills eines Projekts aus `.agents/skills.json` wiederherstellen |
| `list` / `list --groups` | Installierte Skills bzw. Gruppenbaum |
| `info <name\|ref>` | Details zu einem Skill — installiert oder noch nicht |
| `sync` / `sync --update` | Lockfile → Ist-Zustand, bzw. auf neuen Commit ziehen |
| `rollback <name>` | Letztes Update eines Skills rückgängig machen |
| `remove <name> [--prune]` | Install + alle Gruppen-Links weg; `--prune` löscht auch den Clone |
| `adopt [pfad…]` | Bestehende echte Verzeichnisse unter `skills/` übernehmen |
| `doctor` | Meldet Inkonsistenzen in Workspace und Projekt, ändert nie etwas |

Referenzformen für `add`: `owner/repo`, `owner/repo/skill-id`, `owner/repo/skill@ref`,
`https://github.com/owner/repo/tree/main/skills/x`, `git@github.com:owner/repo.git`, oder die
Nummer einer Zeile aus der letzten Suche.

Andere Hosts gehen über ihre URL oder ein Host-Präfix:
`https://codeberg.org/owner/repo/src/branch/main/skills/x` (Forgejo, Gitea),
`https://gitlab.com/owner/repo/-/tree/main/skills/x` (GitLab), `git@codeberg.org:owner/repo.git`,
`ssh://git@host/owner/repo.git` oder `codeberg.org/owner/repo/skills/x`. Geklont wird über
`https://<host>/<owner>/<repo>.git`; wer SSH braucht, leitet das per `git config
url.<ssh>.insteadOf` um. Projekte in verschachtelten GitLab-Gruppen werden noch nicht
unterstützt. Die Suche bleibt bei GitHub und den Registries.

Skills aus einem Repo teilen sich einen Clone und damit einen Commit. Bewegt `add` den Clone —
mit `--update`, oder weil ein frisch gepushter Skill im bestehenden Clone noch fehlt und
`add` deshalb einmal nachlädt —, ziehen die Lockfile-Einträge aller Skills aus diesem Repo
mit. `sync` checkt jeden Clone auf den gelockten Commit aus; widersprechen sich Einträge eines
Repos (Lockfiles älterer Versionen), gewinnt der neueste. `doctor` meldet beides
(`inconsistentRepositoryCommit`, `commitMismatch`).

`owner/repo` ohne Skill-ID installiert **alle** Skills des Repos.

## Typischer Ablauf

```sh
skiller search swiftui
skiller add 3 --group swiftui
skiller link ios swiftui-expert-skill    # derselbe Skill, zweite Gruppe
skiller list --groups

cd /Volumes/Code/my-app
skiller apply ios                        # → .claude/skills/
```

## Gruppen in Gruppen

Eine Gruppe kann eine andere aufnehmen. `skiller link` unterscheidet selbst, ob der Name ein
Skill oder eine Gruppe ist:

```sh
skiller link ios swift swiftui           # skills/ios/swift → ../swift
```

Ist ein Name beides, bricht `link` ab und verlangt `--as-group` — raten wäre hier die
schlechtere Antwort. Selbstverschachtelung (`link ios ios`, oder eine Gruppe in ihren eigenen
Unterbaum) wird abgelehnt, weil das den Verzeichnisbaum unendlich macht. Ein Ringschluss über
Geschwistergruppen (`ios → swift → ios`) ist dagegen erlaubt: `apply` erkennt ihn, meldet den
Weg und läuft weiter.

Gruppen-Links stehen bewusst *nicht* im Lockfile. `skills/` ist deine Ablage; nur
Skill-Mitgliedschaft ist etwas, das `sync` sinnvoll wiederherstellen kann.

## In ein Projekt ausrollen

`apply` löst die genannten Gruppen samt aller Untergruppen auf und legt das Ergebnis **flach**
in `.claude/skills/` des aktuellen Verzeichnisses ab:

```sh
skiller apply ios --dry-run              # erst anschauen
skiller apply ios vpbank                 # mehrere Gruppen auf einmal
skiller apply ios --clean                # bestehende Symlinks vorher wegräumen
```

```
.claude/skills/
├── swift-concurrency → /Volumes/Tools/agentic-workspace/installs/swift-concurrency
└── swiftui-expert    → /Volumes/Tools/agentic-workspace/installs/swiftui-expert
```

Die Zwischenebenen `ios`, `swift` und `swiftui` tauchen nicht auf. Ein Skill, der über mehrere
Gruppen erreichbar ist, wird einmal verlinkt.

Drei Entscheidungen dahinter:

- **Absolute Links.** Innerhalb des Workspace sind alle Links relativ, damit er verschiebbar
  bleibt. Projekt und Workspace bewegen sich aber unabhängig voneinander — ein relativer Pfad
  wäre hier unlesbar und beim ersten Verschieben falsch.
- **Ziel ist `installs/<name>`, nicht der Clone.** `sync --update` erreicht damit alle
  ausgerollten Projekte, ohne dass `apply` erneut laufen muss.
- **Fremdes bleibt liegen.** Was nicht aus diesem Workspace stammt, fasst `apply` nicht an, und
  `--clean` entfernt ausschliesslich Symlinks — nie echte Verzeichnisse.

Ohne `--clean` bleiben Links aus einem früheren `apply` bestehen; sie werden am Ende
aufgezählt, damit ein Projekt bewusst mehrere Gruppensätze führen kann.

Die Links zeigen in einen maschinenlokalen Workspace und kommen deshalb in `.gitignore` —
einzeln, in einem eigenen Block:

```
# >>> skiller
.claude/skills/swift-concurrency
.claude/skills/swiftui-expert
# <<< skiller
```

`apply` und `--clean` pflegen nur diesen Block; alles ausserhalb bleibt unangetastet, und der
Rest von `.claude/` (`settings.json`, bewusst eingecheckte Skills) lässt sich weiter
versionieren. Eine `.claude/`-Zeile älterer Versionen wird ersetzt, wenn `.claude/` nur
Skill-Links enthält; liegt dort mehr, bleibt sie stehen und `apply` weist darauf hin. Fehlt
die Datei und ist das Verzeichnis kein Git-Repository, passiert nichts; `--no-gitignore`
schaltet es ganz ab.

## Mit dem Team teilen

Absolute Links in den eigenen Workspace helfen niemandem sonst. Das eingecheckte Manifest
`.agents/skills.json` hält pro Skill fest, wie er ins Projekt kommt:

```json
{
  "skills": {
    "swiftui-expert": { "mode": "vendor", "source": "github.com/owner/repo/skills/swiftui-expert", "commit": "a1b2c3d…", "hash": "sha256:…" },
    "swift-testing":  { "mode": "link",   "source": "github.com/owner/repo/swift-testing-expert", "commit": "e4f5a6b…" },
    "app-metadata":   { "mode": "local" }
  },
  "version": 1
}
```

- **`vendor`** (`skiller apply --vendor <gruppe>`): Der Skill wird nach
  `.agents/skills/<name>/` kopiert und eingecheckt, `.claude/skills/<name>` ist ein relativer,
  ebenfalls eingecheckter Link. Nach `git clone` funktioniert alles ohne Tool — Claude Code,
  Codex, wer auch immer. Eine von Hand geänderte Kopie überschreibt `apply` nicht; `doctor`
  meldet sie (`vendorModified`).
- **`link`** (`skiller apply --pin <gruppe>`): Eingecheckt wird nur der Manifest-Eintrag mit dem
  Commit; die Links bleiben lokal und ignoriert. `skiller install` stellt den Zustand her,
  ohne skiller tut das das generierte `scripts/install-skills.sh` (git, jq, ln).
- **`local`**: Der Skill gehört dem Repo und liegt in `.agents/skills/`. skiller verlinkt ihn
  nur nach `.claude/skills/`. Einträge dieser Art schreibt man von Hand; `install` weist auf
  Verzeichnisse in `.agents/skills/` hin, die im Manifest fehlen.

`--vendor` verteilt einen Skill im Projekt-Repo weiter. Skills mit `⚠ licence?` lehnt es
deshalb ab, solange nicht `--allow-unknown-licence` dabei ist.

`skiller install` holt fehlende gepinnte Skills in den eigenen Workspace und checkt den
gepinnten Commit aus — aber nur, wenn der Clone allein diesem Skill dient. Ein geteilter Clone
bedient auch andere Projekte; dort meldet `install` die Abweichung, und `--checkout` bewegt
ihn trotzdem.

## Migration bestehender Verzeichnisse

`skills/` enthält oft schon von Hand hinkopierte Skills. `adopt` verschiebt sie nach
`installs/` und hinterlässt am alten Ort einen Symlink — die Gruppierung bleibt also erhalten:

```sh
skiller adopt --dry-run          # erst anschauen
skiller adopt                    # alle Kandidaten unter skills/
skiller adopt --suggest          # zusätzlich nach Upstream-Quellen suchen
```

Adoptierte Skills haben keinen Upstream: `installs/<name>` ist die einzige Kopie ihres
Inhalts. `remove` verlangt deshalb explizit `--prune`.

## Quellen

**Community-Registry** (`majiayu000/claude-skill-registry`) — statisches Artefakt auf
raw.githubusercontent.com, rund 160'000 Skills in 256 Shards. Einzige Quelle mit
**Beschreibung und Lizenz pro Skill**. Muss einmal lokal indexiert werden:

```sh
skiller index --refresh     # ~18 MB, ca. 5 s
skiller index               # Status, Alter, Anzahl
```

Danach ist die Suche offline und ohne Rate-Limit — rund 60 ms über alle 160k Records. Der
Index liegt in `$XDG_CACHE_HOME/skiller` bzw. `~/.cache/skiller` (43 MB) und ist
workspace-unabhängig. Upstream regeneriert etwa täglich.

**skills.sh** — `GET https://www.skills.sh/api/search?q=…`, keyless. Liefert `owner/repo` und
Skill-ID sowie Install-Zahlen, aber keine Beschreibung.

**GitHub Code-Search** — `filename:SKILL.md <query>`, liefert den exakten Pfad im Repo.
Braucht ein Token: `GITHUB_TOKEN` → `GH_TOKEN` → `gh auth token`. Ohne Token meldet die
Suche eine Warnung und liefert die übrigen Quellen. Die Repo-Beschreibung wird bewusst
*nicht* als Skill-Beschreibung angezeigt — sie beschreibt die Sammlung, nicht den Skill.

### Ranking

Die Listen werden per **Reciprocal Rank Fusion** zusammengeführt: nur die Position innerhalb
der jeweiligen Trefferliste zählt, nicht die absolute Zahl. Sonst würden die Install-Zahlen
von skills.sh (fünfstellig) jeden GitHub-Treffer (kein Popularitätssignal) verdrängen. Ein
Skill, den mehrere Quellen kennen, wandert nach oben.

Danach greift ein **Diversitäts-Cap von 3 Treffern pro Repository**. Aggregator-Repos
spiegeln hunderte Skills; ohne Cap belegte ein einziger Mirror 8 von 20 Zeilen und verdrängte
die Repos, aus denen die Skills tatsächlich stammen. Zurückgehaltene Zeilen füllen am Ende
auf, damit die Trefferzahl stimmt.

### Deduplizierung

Der Schlüssel ist `owner/repo/<verzeichnisname>`, nicht der volle Pfad — die Quellen
schreiben denselben Skill unterschiedlich (`swift-concurrency` vs. `skills/swift-concurrency`).
Beim Zusammenführen gewinnt die spezifischere Referenz, weil sie ohne Suche im Clone auflöst.

### Vor der Installation nachsehen

```sh
skiller info swiftui-pro                                      # installiert
skiller info avdlee/swift-testing-agent-skill/swift-testing-expert   # noch nicht
```

Bei installierten Skills kommt die Beschreibung aus dem SKILL.md-Frontmatter und ist
vollständig; dazu Quelle, Commit, Gruppen und der Verzeichnisinhalt. Bei nicht installierten
stammt sie aus dem Registry-Index und ist dort upstream auf 200 Zeichen gekürzt — für eine
Vorschau reicht das.

### Lizenzen

Die Registry klassifiziert jeden Skill (`license`, `distribution`). In der Suchausgabe steht
die Lizenz hinter der Popularität; `⚠ licence?` markiert `NOASSERTION` oder `restricted` —
also Skills, deren Lizenz GitHub nicht eindeutig zuordnen konnte. Für den Einsatz in
Kundenprojekten ist das vor der Installation relevant, nicht danach.

## Namenskollisionen

`installs/` ist flach, Skill-Verzeichnisnamen sind es nicht. Wenn zwei Repos denselben Namen
mitbringen, bricht `add` ab statt zu überschreiben:

```
Error: 'swiftui' is already installed from rshankras/claude-code-apple-skills/skills/swiftui;
majiayu000/claude-skill-registry-data/data/swiftui wants the same name.
Re-run with --as <name> — the usual convention is 'swiftui@<owner>'.
```

## Entwicklung

```sh
swift build
swift test
```

Die Logik liegt vollständig in `SkillerKit`; `SkillerCLI` ist nur Argument-Parsing und
Ausgabe.
