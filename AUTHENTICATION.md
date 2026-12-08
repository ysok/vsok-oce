# Authentication and credential ownership

This runbook separates credentials into layers. Each team member uses their own
credentials for every layer they need.

## Credential layers

| Layer | Credential | Owner | Where it is used |
|---|---|---|---|
| Red Hat Kerberos | Kerberos principal and password | Each user | `kinit` |
| AWS SAML | Temporary AWS credentials | Each user | `rh-aws-saml-login` |
| ROSA/OCM | Red Hat SSO authorization code | Each user | `rosa login --use-auth-code` |
| OpenShift | `cluster-admin` password | Cluster creator, recovery only | `oc login` |
| OCE bootstrap administrator | Email and generated password | Cluster creator, recovery only | OCE Console |
| OCE service key | Bootstrap or issued service key | Cluster creator or delegated administrator | `occ` and API scripts |
| Model provider | `OPENAI_API_KEY` or `ENMAAS_KEY` | Each user or Agent owner | OCE credential source |
| Browser session | OCE Console session | Each user | Browser chat and Agent UI |

## Per-user files

Copy the examples once:

```bash
cp config.env.example config.env
cp secrets.env.example secrets.env
chmod 600 config.env secrets.env
```

Edit `config.env` for your cluster name, Kerberos principal, administrator
email, and any environment-specific ROSA values. Edit `secrets.env` for the
model-provider keys you use.

Both files are ignored by Git and must not be shared:

```text
config.env
secrets.env
```

Generated files are also private:

```text
cluster.env
oce.env
~/.local/state/openclaw-enterprise/<cluster-name>/
```

## Refresh cluster credentials

Use your own principal and AWS role:

```bash
kinit <your-kerberos-principal>

export $(rh-aws-saml-login \
  <your-aws-role-name> \
  --output env)

aws sts get-caller-identity
rosa login --use-auth-code
```

Expected checks:

- `aws sts get-caller-identity` shows the AWS account configured in `config.env`.
- `rosa whoami` shows the expected OCM organization and account.
- `oc whoami` succeeds after OpenShift login.

If `oc` is not logged in:

```bash
rosa describe admin -c <your-cluster-name>
oc login <your-cluster-api-url> --username cluster-admin
```

Use the password printed by `rosa describe admin`. Do not share it.

## OCE bootstrap credentials

`create-oce.sh` generates:

```text
initial-admin-password
initial-admin-service-key.json
```

in the private OCE state directory.

Treat these as installation-recovery credentials:

- Do not share the bootstrap password.
- Do not share the bootstrap service-key file.
- Do not commit or package these files.
- Use them only to bootstrap, recover, or administer your own test installation.
- For a shared installation, configure OIDC and named OCE accounts, then issue
  narrowly scoped service keys if API automation is required.

The service key authenticates the `occ` CLI and scripts in this runbook. It is
not a substitute for human sign-in and does not represent a browser user.

## Model-provider credentials

Scripts read model keys in this order:

1. An existing environment variable.
2. `secrets.env`.
3. An interactive prompt, when a terminal is available.

For example:

```bash
export OPENAI_API_KEY='<your-openai-key>'
export ENMAAS_KEY='<your-enmaas-key>'
```

Or place them in `secrets.env`:

```bash
OPENAI_API_KEY='<your-openai-key>'
ENMAAS_KEY='<your-enmaas-key>'
```

OCE stores the selected key as a managed credential source and does not print
it back. The key is bound to the Agent that uses it. Rotating a key requires
updating that OCE credential source and deploying a new Agent revision.

## Shared-cluster policy

This runbook is designed for a personal or per-team test cluster. If multiple
people share one OCE installation:

1. Do not share bootstrap credentials.
2. Configure an external OIDC provider.
3. Create named OCE accounts for each person.
4. Grant only the required Namespace, Agent, Configuration, and credential-source
   permissions.
5. Issue separate service keys only when API automation is required.
6. Each member can set `OCC_NAMESPACE`, `OCC_SERVICE_KEY_FILE`, and if needed
   `OCC_URL` in their local `config.env`; the scripts preserve those values over
   the generated installation-wide `oce.env`.
7. Keep model-provider credentials in separate Agents or Namespaces when they must
   not be shared.

For a personal test cluster, each user creates their own ROSA cluster, OCE
installation, and model credential sources.

## Rotation

| Credential | Rotation |
|---|---|
| Kerberos | Run `kinit` again after expiry. |
| AWS SAML | Run `rh-aws-saml-login` again. |
| ROSA/OCM | Run `rosa login --use-auth-code` again. |
| OpenShift `cluster-admin` | Run `rosa create admin` only if intentional. |
| OCE model key | Update the OCE credential source and redeploy the Agent. |
| OCE service key | Issue a replacement, switch clients, verify, then revoke the old key. |

Never paste a credential into a shared issue, chat message, log, or screenshot.
