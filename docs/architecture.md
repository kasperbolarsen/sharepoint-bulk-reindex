# Solution architecture

## Blog overview

This simplified view shows the main flow shared by the deployed solution and
the scalability redesign, without implementation details.

```mermaid
flowchart LR
    User["User"] -->|"Start a run"| Functions["Azure Functions"]
    Functions <-->|"Work and progress"| Storage[("Azure Storage")]
    Functions -->|"Request reindex"| Sites["SharePoint sites and libraries"]
    Functions -->|"Publish HTML and CSV"| Reports["SharePoint reports"]
    User -->|"Read results"| Reports
```

Azure Functions coordinates the work, Azure Storage tracks progress, and
SharePoint receives the reindex requests and hosts the reports. Users read
reports through their existing SharePoint permissions. An accepted request does
not mean search indexing has finished.

## Detailed diagrams

The first detailed diagram describes the previous deployed design. The second
describes the scalability redesign for large tenants. **The redesign is deployed
to the test environment with all functions disabled and preview mode on.
Search-based execution and production-scale behaviour have not been verified.**

### Previous deployed design

```mermaid
flowchart LR
    Operator["Operator"]
    Reader["Report reader"]

    subgraph Azure["Azure"]
        subgraph Functions["Azure Functions: Flex Consumption, PowerShell"]
            Start["StartReindexRun<br/>HTTP POST"]
            Worker["ProcessIndexListsOrSites<br/>timer: one site per tick"]
            Publisher["PublishReindexReports<br/>timer: every five minutes"]
        end

        subgraph Storage["Storage account"]
            Queue[("reindex-sites<br/>one message per site")]
            Poison[("reindex-sites-poison")]
            Runs[("ReindexRuns<br/>run and worker control")]
            Sites[("ReindexSites<br/>site outcomes")]
        end

        Identity["User-assigned<br/>managed identity"]
        Insights["Application Insights<br/>and Log Analytics"]
        Alert["Exception alert<br/>and email action group"]
    end

    subgraph M365["Microsoft 365 tenant"]
        Admin["SharePoint tenant admin"]
        Target["Selected SharePoint sites"]
        Reports["SharePoint document library<br/>HTML and CSV reports"]
    end

    Operator -->|"HTTPS + function key<br/>report destination URL"| Start
    Start -->|"enumerate detailed sites<br/>and apply selection filters"| Admin
    Start -->|"register run and sites"| Runs
    Start --> Sites
    Start -->|"initial reports"| Reports
    Start -->|"enqueue selected sites"| Queue
    Start -->|"run ID and report URLs"| Operator

    Worker -->|"receive and acknowledge"| Queue
    Worker -->|"unclassified failures<br/>after five attempts"| Poison
    Worker -->|"read controls / write outcomes"| Runs
    Worker --> Sites
    Worker -->|"check site state and tenant access"| Admin
    Worker -->|"request reindex<br/>(unless preview or skipped)"| Target

    Publisher -->|"read progress"| Runs
    Publisher --> Sites
    Publisher -->|"refresh reports"| Reports
    Reader -->|"SharePoint permissions"| Reports

    Identity -.->|"access to storage and SharePoint"| Functions
    Functions -.->|"telemetry"| Insights
    Insights --> Alert
    Alert --> Operator
```

The HTTP start performs discovery and registration before returning, so it is
unsuitable for very large tenants. Site messages also have a limited queue
retention period. A successful reindex request means SharePoint accepted it,
not that search indexing has finished.

### Scalability redesign: target

```mermaid
flowchart LR
    Operator["Operator"]
    Reader["Report reader"]

    subgraph Azure["Azure"]
        subgraph Functions["Azure Functions: Flex Consumption, PowerShell"]
            Start["StartReindexRun<br/>HTTP POST; return 202"]
            Discovery["DiscoverReindexSites<br/>queue trigger"]
            Worker["ProcessIndexListsOrSites<br/>timer; bounded work per tick"]
            Control["ControlReindexRun<br/>pause / resume / stop"]
            Publisher["PublishReindexReports<br/>timer"]
        end

        subgraph Storage["Storage account"]
            DiscoveryQueue[("reindex-discovery<br/>run ID")]
            Poison[("reindex-discovery-poison")]
            Runs[("ReindexRuns<br/>run state and worker control")]
            Sites[("ReindexSites<br/>site outcomes")]
            Work[("ReindexWork<br/>pending work and retry time")]
        end

        Identity["User-assigned<br/>managed identity"]
        Insights["Application Insights<br/>and Log Analytics"]
        Alert["Exception alert<br/>and email action group"]
    end

    subgraph M365["Microsoft 365 tenant"]
        Admin["SharePoint tenant admin"]
        Target["Selected sites or lists/libraries"]
        Reports["SharePoint document library<br/>summary HTML and full CSV"]
    end

    Operator -->|"HTTPS + function key<br/>report destination URL"| Start
    Start -->|"validate destination"| Admin
    Start -->|"create run"| Runs
    Start -->|"initial reports"| Reports
    Start -->|"queue run ID"| DiscoveryQueue
    Start -->|"202, run ID<br/>and report URLs"| Operator

    DiscoveryQueue --> Discovery
    Discovery -->|"search for lists/libraries<br/>or discover sites; apply filters"| Admin
    Discovery -->|"batch-register progress"| Sites
    Discovery -->|"batch-register work"| Work
    Discovery -->|"update run state"| Runs
    DiscoveryQueue -.->|"repeated discovery failure"| Poison

    Operator -->|"HTTPS + function key"| Control
    Control -->|"conditional state update"| Runs
    Worker -->|"check run state and controls"| Runs
    Worker -->|"read due work / retry or remove"| Work
    Worker -->|"write outcomes"| Sites
    Worker -->|"detailed site-state check"| Admin
    Worker -->|"request reindex<br/>(unless preview or skipped)"| Target

    Publisher -->|"read run and site progress"| Runs
    Publisher --> Sites
    Publisher -->|"publish reports"| Reports
    Reader -->|"SharePoint permissions"| Reports

    Identity -.->|"access to storage and SharePoint"| Functions
    Functions -.->|"telemetry"| Insights
    Insights --> Alert
    Alert --> Operator
```

Search runs select lists/libraries using KQL and a collapse specification.
Discovery reads the site collection URL, owning web URL and list GUID from
search results; the worker requests a list-level reindex. Runs without search
criteria retain site discovery and site-level reindexing.

The target separates the quick HTTP request from discovery and uses
Table Storage for durable per-site work rather than long-lived queue messages.
The worker starts with one site per tick and can be tuned cautiously. It checks
current filters and site state, backs off on throttling, and suspends on
confirmed tenant-wide authentication failures. A recorded terminal outcome
prevents ordinary duplicate processing; a request can still be repeated if
SharePoint accepts it but the outcome cannot be persisted.

The target reports retain full site detail in CSV while limiting HTML detail.
Large-run refreshes are intended to be less frequent; run status changes prompt
a refresh. Pause and stop prevent new work from starting, but cannot undo an
already submitted request.

The installed SPFx solution also has two separate boundaries: the progress
web part reads report files using the viewer's SharePoint permissions, while
the operator web part calls a dedicated Function App protected by App Service
authentication, an API audience and the `Reindex.Operator` app role. The
operator app shares the worker's managed identity but has its own deployment
and disabled-by-default endpoint; see the
[operator deployment and security guide](operator-web-part.md).

## Security and deployment boundaries

- The existing run-control HTTP endpoints use HTTPS and function keys. They are
  not private endpoints; network restrictions or private access require
  separate configuration. The operator endpoint is separately protected by
  App Service authentication and its app-role authorization checks.
- The Function App uses a user-assigned managed identity for Azure Storage and
  SharePoint access. SharePoint permissions on the destination library govern
  who can read the reports.
- Bicep provisions infrastructure; function code and PnP.PowerShell dependencies
  are deployed separately. Functions are disabled by default in the template.
- Application Insights supplies telemetry and an exception alert; the email
  receiver is configured in the action group.
