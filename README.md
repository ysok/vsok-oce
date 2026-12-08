# OCE on ROSA — team runbook

This directory contains a repeatable command-line workflow for creating a
personal ROSA Hosted Control Plane cluster, installing **OpenClaw Enterprise
(OCE)**, and deploying OpenAI- and EnMaaS-backed Codex Agents.

The scripts are intended for a personal or small-team test environment. They do
not delete or recreate an existing ROSA cluster unless you explicitly run the
ROSA cleanup commands.

---

## 1. Scripts

| Script | Purpose |
|---|---|
| [`create-rosa-cluster.sh`](create-rosa-cluster.sh) | Create or reuse a ROSA HCP cluster and write `cluster.env`. |
| [`create-oce.sh`](create-oce.sh) | Install OCE on a clean cluster, or reconcile an existing installation with `ALLOW_EXISTING=1`. |
| [`create-agent.sh`](create-agent.sh) | Create and deploy an OpenAI-backed Codex Agent. |
| [`create-enmaas-agent.sh`](create-enmaas-agent.sh) | Create and deploy an EnMaaS-backed Codex Agent. |
| [`enable-browser-chat.sh`](enable-browser-chat.sh) | Enable browser chat for an OpenAI-backed Agent saved by `create-agent.sh`. |
| [`chat-test.sh`](chat-test.sh) | Send one CLI chat turn to a selected Agent. |
| [`occ.sh`](occ.sh) | Run `occ` with the selected Agent’s saved OCE state. |
| [`reset-oce.sh`](reset-oce.sh) | Remove OCE and its test dependencies while retaining the ROSA cluster. |
| [`lib-agent-state.sh`](lib-agent-state.sh) | Shared helper that maps Agent names to private state files. |
| [`lib-oce-env.sh`](lib-oce-env.sh) | Shared helper that loads private config and preserves per-user OCE overrides. |

Run any script with `--help` for its options.

### Renamed scripts

Earlier versions of this runbook used personal names. Use these names now:

| Old name | New name |
|---|---|
| `create-vsok-oce.sh` | `create-oce.sh` |
| `create-vsok-agent.sh` | `create-agent.sh` |
| `create-vsok-enmaas-agent.sh` | `create-enmaas-agent.sh` |
| `enable-vsok-browser-chat.sh` | `enable-browser-chat.sh` |
| `reset-vsok-oce.sh` | `reset-oce.sh` |

---

## 2. One-time setup

### 2.1 Install prerequisites

macOS tools:

```bash
brew install git jq yq awscli rosa-cli openshift-cli helm mise
uv tool install rh-aws-saml-login -p python3.14
```

OCE also uses tools pinned by its repository through `mise`.

### 2.2 Create private configuration

Copy the examples:

```bash
cp config.env.example config.env
cp secrets.env.example secrets.env
chmod 600 config.env secrets.env
```

Edit `config.env`:

- Set `CLUSTER_NAME` to a unique lowercase name, for example
  `<your-username>-oce`.
- Set `KERBEROS_PRINCIPAL` to your own principal.
- Set `OCC_ADMIN_EMAIL` to your own email address.
- Review the AWS, ROSA, subnet, and OIDC values with your team.
- Set `OCE_REPO` only if `openclaw-enterprise` is not checked out as a sibling
  directory named `../openclaw-enterprise`.
- For a shared OCE installation, set `OCC_NAMESPACE`, `OCC_SERVICE_KEY_FILE`,
  and, if needed, `OCC_URL` to your personal Namespace, issued service key, and
  shared OCE API URL. Leave them unset for a personal cluster created by these
  scripts.

Edit `secrets.env` and add only the model keys you use:

```bash
OPENAI_API_KEY='<your-openai-api-key>'
ENMAAS_KEY='<your-enmaas-key>'
```

Do not share, commit, or package:

```text
config.env
secrets.env
cluster.env
oce.env
~/.local/state/openclaw-enterprise/<cluster-name>/
```

See [AUTHENTICATION.md](AUTHENTICATION.md) for the credential layers, rotation,
and shared-cluster policy.

---

## 3. Authenticate with your own credentials

Refresh cluster credentials in this order:

```bash
kinit <your-kerberos-principal>

export $(rh-aws-saml-login \
  <your-aws-role-name> \
  --output env)

aws sts get-caller-identity

rosa login --use-auth-code
```

Verify:

```bash
aws sts get-caller-identity
rosa whoami
```

The AWS account must match `AWS_ACCOUNT` in `config.env`.

---

## 4. Create the ROSA cluster

```bash
./create-rosa-cluster.sh
```

The script:

1. Checks and installs required tools.
2. Uses your Kerberos and AWS SAML credentials.
3. Logs in to ROSA through your own Red Hat SSO account.
4. Creates a ROSA HCP cluster.
5. Waits for installation.
6. Creates the `cluster-admin` user if needed.
7. Writes `cluster.env`.

Log in to OpenShift:

```bash
source cluster.env
rosa describe admin -c "$CLUSTER_NAME"
oc login "$API_URL" --username cluster-admin
```

Use the password printed by `rosa describe admin`. Store it in your private
password manager; it is not written into this directory.

---

## 5. Install OCE

On a clean cluster:

```bash
./create-oce.sh
```

The script:

1. Uses or clones the `openclaw-enterprise` repository.
2. Installs pinned repository tools.
3. Selects two worker nodes for OCE control and Agent workloads.
4. Installs cert-manager, Agent Sandbox, OpenShell, and PostgreSQL.
5. Prepares private OCE inputs.
6. Installs the OCE Helm release.
7. Applies the Console Route.
8. Writes `oce.env`.

To reconcile or upgrade an existing OCE installation:

```bash
ALLOW_EXISTING=1 ./create-oce.sh
```

This preserves the database, Agents, Configurations, credential sources,
private routing, and browser-chat settings. It is not a clean reset.

---

## 6. Create an OpenAI-backed Agent

```bash
./create-agent.sh --agent-name codex --chat
```

The script:

1. Reads `OPENAI_API_KEY` from the environment, `secrets.env`, or prompts you.
2. Installs private Agent routing the first time it runs.
3. Registers an OpenAI credential source.
4. Creates a Codex Agent Configuration and Agent.
5. Grants the Agent access to its credential source.
6. Deploys the Agent.
7. Sends a test chat turn when `--chat` is supplied.

Enable browser chat:

```bash
./enable-browser-chat.sh --agent-name codex --chat
```

The EnMaaS script also requires private routing, so create this first Agent
before creating an EnMaaS Agent on a fresh installation.

---

## 7. Create an EnMaaS-backed Agent

```bash
./create-enmaas-agent.sh --agent-name enmaas --chat
```

The script:

1. Reads `ENMAAS_KEY` from the environment, `secrets.env`, or prompts you.
2. Approves the EnMaaS endpoint:

   ```text
   <your-enmaas-host>:443
   POST /v1/responses
   ```

3. Registers an EnMaaS static credential source.
4. Creates a dedicated Codex Agent Configuration and Agent.
5. Applies the EnMaaS model-provider override:

   ```text
   protocol: openai-responses
   baseUrl: <your-enmaas-base-url>
   ```

6. Deploys the Agent.
7. Publishes and verifies its browser endpoint.
8. Sends a test chat turn when `--chat` is supplied.

OpenAI and EnMaaS are separate Agents. A single deployed Agent revision uses
one model provider and one model credential; it does not switch dynamically
between OpenAI and EnMaaS.

---

## 8. Use OCE

### 8.1 Browser

1. Open the OCE Console URL printed by `create-oce.sh`.
2. Sign in with the bootstrap administrator email configured in `config.env`.
3. Read the generated password:

   ```bash
   source oce.env
   cat "$OCC_INPUT_DIRECTORY/initial-admin-password"
   ```

4. Open **Agents**.
5. Select an Agent.
6. Choose **Open chat** or **Open Agent UI**.

For a personal test cluster, the bootstrap administrator is acceptable. For a
shared installation, configure OIDC, create named user accounts, and stop using
the bootstrap administrator for daily work.

### 8.2 CLI chat

OpenAI Agent:

```bash
./chat-test.sh --agent codex "Introduce yourself and explain what you can do."
```

EnMaaS Agent:

```bash
./chat-test.sh --agent enmaas "Introduce yourself and explain what you can do."
```

Full JSON response:

```bash
./chat-test.sh --agent codex --raw "Reply with exactly: OK"
```

### 8.3 OCC CLI wrapper

OpenAI Agent:

```bash
./occ.sh --agent codex agent get @agent
./occ.sh --agent codex agent deployment-status @agent @deployment
./occ.sh --agent codex agent logs @agent
```

EnMaaS Agent:

```bash
./occ.sh --agent enmaas agent get @agent
./occ.sh --agent enmaas agent deployment-status @agent @deployment
./occ.sh --agent enmaas agent logs @agent
```

The shortcuts expand to the selected Agent’s saved IDs:

```text
@agent
@deployment
```

---

## 9. Redeploy an Agent

OpenAI:

```bash
./create-agent.sh --agent-name codex --redeploy --chat
```

EnMaaS:

```bash
./create-enmaas-agent.sh --agent-name enmaas --redeploy --chat
```

Redeployment stops the active managed-credential revision, creates a new
immutable revision, and waits for it to succeed.

---

## 10. Rotate a model key

Update the key in `secrets.env` or export it, then update the existing OCE
credential source and redeploy.

OpenAI:

```bash
source oce.env
source "$OCC_INPUT_DIRECTORY/agents/codex.env"

UPDATE_FILE="$(mktemp)"
printf '%s' "$OPENAI_API_KEY" |
  jq -Rs '{secret: gsub("\n"; "")}' > "$UPDATE_FILE"

"$OCE_REPO/deploy/rhoai/bin/occ" \
  --namespace "$OCC_NAMESPACE" \
  --url "$OCC_URL" \
  --service-key-file "$OCC_SERVICE_KEY_FILE" \
  credential-source update "$SOURCE_ID" \
  --file "$UPDATE_FILE"
rm -f "$UPDATE_FILE"

./create-agent.sh --agent-name codex --redeploy --chat
```

EnMaaS uses the same OCE credential-source update flow with `ENMAAS_KEY` and
the EnMaaS Agent state file.

---

## 11. Reset OCE without deleting ROSA

Inspect first:

```bash
./reset-oce.sh --dry-run
```

Execute:

```bash
./reset-oce.sh --yes
```

The reset:

1. Deletes Agents through the OCE API.
2. Uninstalls OCE, OpenShell, and Envoy Gateway releases.
3. Deletes OCE/OpenShell/Agent Sandbox/Envoy/PostgreSQL namespaces.
4. Removes related cluster-scoped resources.
5. Removes OCE worker labels.
6. Backs up local private state by default.
7. Retains the ROSA cluster and `cluster.env`.

Then reinstall:

```bash
./create-oce.sh
./create-agent.sh --agent-name codex --chat
./enable-browser-chat.sh --agent-name codex
./create-enmaas-agent.sh --agent-name enmaas --chat
```

Useful reset options:

```text
--delete-cert-manager  Also remove cert-manager and its CRDs.
--no-backup            Delete local private state instead of backing it up.
--force                Skip graceful Agent deletion; recovery only.
```

---

## 12. Delete the ROSA cluster

When the entire cluster is no longer needed:

```bash
source cluster.env
rosa delete cluster -c "$CLUSTER_NAME" --watch
```

Wait for deletion to finish, then remove only the cluster-specific operator
roles:

```bash
rosa delete operator-roles --prefix <cluster-specific-prefix>
```

Do **not** delete the shared OIDC provider.

---

## 13. State files

Private OCE state is stored under:

```text
~/.local/state/openclaw-enterprise/<cluster-name>/
```

New Agent state files use:

```text
~/.local/state/openclaw-enterprise/<cluster-name>/agents/<agent-name>.env
```

The scripts retain compatibility with these earlier state names:

```text
agent.env          → vsok-codex
enmaas-agent.env   → vsok-enmaas
```

Never share these files. They contain resource IDs and paths to OCE
credentials.

---

## 14. Sharing this runbook

Safe to share:

```text
README.md
AUTHENTICATION.md
config.env.example
secrets.env.example
*.sh
.gitignore
```

Do not share:

```text
config.env
secrets.env
cluster.env
oce.env
oce.env.backup-*
~/.local/state/openclaw-enterprise/
```

To create a shareable archive without private files:

```bash
tar -czf ../oce-rosa-runbook.tar.gz \
  README.md AUTHENTICATION.md \
  config.env.example secrets.env.example \
  .gitignore *.sh
```

Before sharing any other archive, verify that no private generated file is
included.

---

## 15. Troubleshooting

### OpenShift session expired

Refresh Kerberos, AWS SAML, ROSA, and OpenShift as shown in
[AUTHENTICATION.md](AUTHENTICATION.md).

### Model key was updated but the Agent still uses the old key

OCE stores the key in a credential source. Updating `secrets.env` alone does
not change the already-registered credential. Update the credential source and
redeploy the Agent.

### `openclaw-postgres` remains `Terminating`

Use the current `reset-oce.sh`. It deletes the PostgreSQL custom resource
before deleting its Namespace and removes a stale operator finalizer if needed.

### Browser chat does not open

1. Sign in to the OCE Console first.
2. Reopen the Agent page.
3. Select **Open chat** or **Open Agent UI**.
4. Confirm the Agent is running with `./occ.sh --agent <name> agent get @agent`.

---

## 16. References

- [OCE deployment on OpenShift](https://github.com/red-hat-data-services/openclaw-enterprise/blob/main/deploy/rhoai/README.md)
- [OCE first OpenShift Agent](https://github.com/red-hat-data-services/openclaw-enterprise/blob/main/deploy/rhoai/manifests/agents/README.md)
- [OCE browser access](https://github.com/red-hat-data-services/openclaw-enterprise/blob/main/deploy/rhoai/manifests/agents/native-admin.md)
- [OCE service API keys](https://github.com/red-hat-data-services/openclaw-enterprise/blob/main/docs/reference/authentication/service-api-keys.md)
