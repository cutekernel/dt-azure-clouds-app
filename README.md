# dt-azure-clouds-app

Sets up and removes the Azure side of Dynatrace monitoring for one subscription: an Entra app with a Dynatrace federated credential, a Monitoring Reader role, and per-region Event Hubs that receive Activity Logs, resource lifecycle events, and optionally resource logs.

## Requirements

- PowerShell 7 (`pwsh`) and Azure CLI 2.40 or later, signed in with `az login`.
- A Dynatrace Azure monitoring configuration created beforehand.
- The issuer, subject, and audience from the Dynatrace Azure connection wizard.

## Permissions

These are the rights of the signed-in user. The script separately grants the Dynatrace app Monitoring Reader on the subscription and Azure Event Hubs Data Receiver on each `rg-dt-*` resource group.

**Platform token.** Create a Dynatrace platform token with these scopes:

| Scope | Used for |
|---|---|
| `extensions:configurations:read` | List the Azure monitoring configuration |
| `storage:buckets:read` | Run the Grail validation queries |
| `storage:logs:read` | Confirm Azure logs arrived |
| `storage:events:read` | Confirm lifecycle events arrived |

Add `storage:metrics:read` when `-MetricVerificationDql` queries metrics.

**Azure roles.** Owner on the subscription. That covers resource-provider registration, the subscription deployment, Event Hubs, diagnostic settings, the Event Grid subscription, and creating and deleting role assignments.

Contributor on the subscription together with User Access Administrator on the subscription covers the same work. Both are required: role assignment create and delete belong to User Access Administrator, and the deployment stops without them.

**Entra ID role.** Cloud Application Administrator or Application Administrator. Either role lets the script create or reuse the app registration, create its service principal, and write the federated credential.

Application Developer is enough only when this run creates the app and that user becomes its owner. Searching every app in the tenant, or writing a federated credential on an app someone else owns, needs Cloud Application Administrator or Application Administrator.

Delete uses the same Azure roles. The Entra app and its federated credential stay in place.

## Setup

If you haven't set anything up yet, create the connection in the Dynatrace Clouds app first. The script reads this connection and stops if none exists.

1. In the Clouds app, click **+ Create Connection**.
2. Give the connection a name.
3. Set the monitoring scope to **Subscription**.
4. Set the authentication method to **Federated credential**.
5. Select **I need a new app**.
6. Click **Save and close**.

Only then run the script, with no arguments, and answer the prompts in the Azure Console by uploading both the arTemplate.jsonc and the clouds_app_setup.ps1:

```powershell
pwsh ./clouds_app_setup.ps1
```

The opening menu is:

1. Set up Dynatrace monitoring
2. Delete Dynatrace monitoring
3. Select resource log categories

Setup then prompts for the subscription, environment type (`PROD` or `DEV`), environment ID, locations, the monitoring configuration (picked from Dynatrace), Event Hubs sizing, the Entra app to create or reuse, and the federated credential values. It then asks which resource log categories to forward.

Option 3 is for an environment that is already onboarded. It asks for the subscription and the environment ID, finds that environment's Event Hubs, and shows the same category menu. It does not create an app, deploy Event Hubs, or change the Activity Log setting. A resource you leave unselected keeps its current categories. A resource you select is set to only the categories you pick. This option is interactive only.

`PROD` uses `<id>.apps.dynatrace.com`. `DEV` uses `<id>.sprint.apps.dynatracelabs.com`.

Sizing options are DevTest, Small (default), Medium, and Large. All use the Standard SKU; they differ in auto-inflate limit and partition count. Retention is 1 day.

When it finishes it writes `dynatrace-azure-onboarding-<id>.json` in the current directory. This report contains tenant and subscription IDs, so don't commit it.

Re-running is safe. Namespaces, role assignments, and producers are reused. The Event Hubs namespace suffix is derived from the subscription and environment, so pass `-EventHubNamespaceSuffix` only if you need a specific one.

## Delete

```powershell
pwsh ./clouds_app_setup.ps1
```

Choose Delete, then the subscription and the environment ID used during setup. The script prints every resource it will delete, by name, and waits for you to type `DELETE`.

It removes only resources that belong to that environment: the `rg-dt-<environment>-*` resource groups and everything inside them, the Event Grid subscription, the Activity Log setting, resource log settings, the deployment records, and the Monitoring Reader role assignment.

It never deletes the Entra app, its federated credential, or anything in Dynatrace. Monitoring Reader is removed only when this script (or an older version of it) created the app, and never while another environment still uses it. Add `-RemoveLegacyMonitoringReader` to also remove it for an app you reused.

## Non-interactive

```powershell
pwsh ./clouds_app_setup.ps1 -NonInteractive -Operation Setup `
    -SubscriptionId <subscription-guid> `
    -EnvironmentType PROD `
    -EnvironmentId <environment-id> `
    -Locations westus,eastus `
    -MonitoringConfigurationId <configuration-id> `
    -FederatedSubject <subject> `
    -FederatedAudience <audience> `
    -Size Small
```

```powershell
pwsh ./clouds_app_setup.ps1 -NonInteractive -Operation Delete `
    -SubscriptionId <subscription-guid> `
    -EnvironmentId <environment-id> `
    -ConfirmDelete
```

`-ConfirmDelete` is required for a non-interactive delete. Without it the script prints the deletion list and stops. Non-interactive setup skips the resource log selection; run once interactively to choose those.

## Useful switches

| Switch | Effect |
|---|---|
| `-SkipValidation` | Skip the traffic and Dynatrace checks. |
| `-SkipProducerConfiguration` | Don't create the Activity Log or Event Grid producers. |
| `-SkipWhatIf` | Skip the ARM what-if preview before deploying. |
| `-MetricTestResourceId` / `-MetricTestName` | Also verify one Azure Monitor metric. |
| `-MetricVerificationDql` | Also run a DQL query against Dynatrace and require results. |

## What "succeeded" means

The script exits with an error unless validation passes: Activity Logs arrive in `dt-logs-evh` and lifecycle events arrive in `dt-events-evh` in the first selected region, and, when a Platform token was given, Dynatrace shows the logs and events. Other regions are deployed but not expected to show traffic. `-SkipValidation` skips these checks.

![Successful run](docs/successful-run.png)
