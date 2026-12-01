# dt-azure-clouds-app

Sets up and removes the Azure side of Dynatrace monitoring for one subscription: an Entra app with a Dynatrace federated credential, a Monitoring Reader role, and per-region Event Hubs that receive Activity Logs, resource lifecycle events, and optionally resource logs.

## Requirements

- PowerShell 7 (`pwsh`) and Azure CLI 2.40 or later, signed in with `az login`.
- A Dynatrace Azure monitoring configuration created beforehand, plus a Platform token with Settings and Extensions permissions.
- The issuer, subject, and audience from the Dynatrace Azure connection wizard.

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

The prompts are: operation, subscription, environment type (`PROD` or `DEV`), environment ID, locations, the monitoring configuration (picked from Dynatrace), Event Hubs sizing, the Entra app to create or reuse, and the federated credential values. It then asks which resource log categories to forward.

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
