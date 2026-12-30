# Frontend Architecture

The dashboard is a Next.js (App Router) + React 19 application at
`control-plane/web/`, deployed as the separate `strato-frontend` container.
This page maps its routes, data layer, component conventions, authentication
flow and build.

The app is a pure API consumer. All state comes from the control plane's JSON
API over cookie-authenticated `fetch`. Requests use relative paths
(`/api/...`, `/auth/...`), and a reverse proxy or the Next dev rewrites route
them, so no backend host is hardcoded.

Package management and scripts use **Bun** (`bun install`, `bun run build`,
`bun run lint`).

## Route structure

Everything lives under `control-plane/web/src/`:

- `app/layout.tsx` — root server component: fonts, `globals.css`, and the
  provider stack.
- `app/page.tsx` — client redirect gate to `/dashboard` or `/login`.
- **`(auth)` group** — unauthenticated flows: `login`, `register`, `claim`
  (passkey claim for admin-created accounts), `onboarding` (first-run org
  creation).
- **`(dashboard)` group** — `(dashboard)/layout.tsx` is the auth wall: it
  redirects unauthenticated users to `/login` (and users with zero orgs to
  `/onboarding`, system admins only from `/dashboard`), and mounts the
  `Sidebar`, `Header`, and the global `MutationWatcher`. Pages cover VMs,
  sandboxes, images, agents, sites, networks, security groups, floating IPs,
  load balancers, DNS zones, storage (devices, volumes, snapshots, buckets),
  projects (with folders), quotas, access, workload identity, admin (users,
  organizations, workload registrations, governance, audit), and settings
  (profile, organization, API keys, CLI sessions, webhooks, project
  integrations).

Two conventions worth knowing:

- Resource details use dynamic segments (`vms/[id]`, `sandboxes/[id]`,
  `agents/[id]`, and `images/[projectId]/[id]`). `/detail?...` URLs are
  server-side redirects to those routes.
- The nav is data-driven: `components/layout/nav.ts` defines a two-level
  `navTree` with active-state helpers. What belongs to the whole installation is
  in its System section, whose routes are under `/admin` and which only system
  administrators see. Frontend routes must not live under a control-plane
  prefix (`lib/control-plane-route-prefixes.json`: `/api`, `/auth`, `/oauth`,
  `/agent`, `/health`, `/organizations`, `/ssf`) — the proxy routes those to
  the control plane.

## Data layer

**API client** (`lib/api/client.ts`): a single generic `apiClient<T>` over
`fetch` with `credentials: "include"` — auth is entirely cookie-session based;
no tokens are stored in JS. It parses Vapor `{reason}`/`{error}` bodies into
an `ApiError`, hard-redirects to `/login` on 401 (except on auth endpoints),
and rewrites generic 403s into a permissions message. Per-resource endpoint
modules (`lib/api/vms.ts`, `sandboxes.ts`, `agents.ts`, `images.ts`,
`networks.ts`, `quotas.ts`, `workload-identity.ts`, ...) carry the types.
`bun run generate:api-types` (openapi-typescript) generates
`src/types/openapi.ts` from the control plane's `openapi.yaml`, and CI fails
when the committed file is stale. API modules import `types/api.ts`, which
binds request and response shapes to the generated schema; feature components
do not import raw wire schemas. Error-to-text conversion lives in
`lib/errors.ts`.

**Server state — TanStack Query** (`providers/query-provider.tsx`; defaults:
60s stale time, stale-query window-focus refetch, one retry). Hooks live one file per
resource under `lib/hooks/`:

- Query keys are arrays led by the resource name — `["vms", { orgId }]`,
  `["vms", id]` — so invalidation can target the leading segment.
- Mutations invalidate in `onSuccess`; live resources poll via
  `refetchInterval` (VMs every 5s; image status polls until it settles).
- `lib/hooks/use-permissions.ts` batches permission checks to the
  authorization API and caches them fail-closed — UI gating asks the backend
  rather than hardcoding roles.

**Follow a mutation to its verdict.** VM and sandbox lifecycle mutations answer
**202 + `{resource, targetGeneration, mutationId}`** (see the
async-mutations section of [overview](./overview.md)). The frontend flow:

1. The mutating component passes what came back to
   `useMutationsStore().watch(acceptedMutation(...))`.
2. `components/vms/mutation-watcher.tsx` — a singleton mounted in the
   dashboard layout so it survives navigation — polls
   `operationsApi.get(mutationId)` every 2s, then toasts the
   outcome and invalidates the resource list for its `resourceKind`. The poll
   re-schedules itself instead of running on an interval, so passes over
   several watched mutations cannot pile up. A mutation is given up on only
   after five consecutive read failures, so one 502 from the proxy does not
   lose the toast.

Every mutation takes that one path, snapshots and deletes included. The watcher
does not read the verdict off the resource's `conditions`, because they forget a
failure: the control plane abandons a failed intent at a new generation, and once
the agent has applied it the resource reads as converged past the failed target.
A 2s poll would usually miss the error and toast a success. The operation keeps
the failure and its reason, and it is also the only thing left to ask
once a delete has removed the resource. The exec wake in `lib/api/sandboxes.ts`
polls the sandbox to see when it runs, and asks the operation when the target
generation moved, to tell a failed wake from another user's change.

Volume Snapshot and Clone are the one place the UI must *not* gate on
`conditions.converged`. Both mirror the backend's guards, and the backend asks
`Volume.bytesAtRest` there — "nothing is mid-write" rather than "the last change
landed" — because nothing clears a failed resize's generation, so gating on
convergence would grey the two verbs out permanently. `lib/volume-guards.ts`
holds that mirror.

**Client state — Zustand.** Exactly one store:
`lib/stores/mutations-store.ts` (the watched-mutations map above, plus a
`usePendingMutation(resourceId)` selector for status badges). Everything
else is server cache or React context: the provider stack
(`providers/index.tsx`) nests Theme → Query → Auth → Organization → Project →
Confirmation, and project selection persists to `localStorage` per
organization.

## Components

One directory per feature under `components/` (vms, sandboxes, images,
agents, networks, quotas, hierarchy, workload-identity, audit, terminal, ...),
with shadcn/ui primitives ("new-york" style, Radix under the hood) in
`components/ui/`. Forms use feature-local React state and the shared input,
label, select, and dialog primitives; toasts are sonner; icons are
lucide-react.

Conventions that keep pages looking like one application:

- **Page frame.** A top-level page is a `PageShell` with a `PageHeader`
  (`components/ui/page-header.tsx`). The title is the page's sidebar label, and
  the create button goes in `actions`. Detail pages use `DetailPageShell` and
  `DetailPageHeader`. Loading, no-organization, and administrator-only states
  come from `components/ui/page-states.tsx`; pages about the current
  organization use `components/layout/org-access-page.tsx`, and their sections
  put the create button in the header with its `PageActions`. A page's main
  table gets no card title, since the page header already names it. Give a card
  a title when the page has more than one section.
- **Colors.** Use `text-success`, `text-warning`, `text-info`, and
  `text-destructive` (and the matching `bg-*/20` and `border-*/30`) for status,
  `neutral` for a status with nothing to report, and `highlight` for a category
  such as an administrator, instead of palette classes such as `text-red-600`.
  `globals.css` defines each for both themes, so no `dark:` pair is needed.
  Consoles and code keep a dark background in both themes: give the element
  `dark bg-terminal`, and the text on it takes the dark theme's colors.
- **Secrets and code.** Show a one-time secret, command, or address with
  `CopyableCode`, and other code with `CodeBlock`
  (`components/ui/copyable-code.tsx`).
- **Lists and forms.** A resource list is a `ResourceTable` with `RowAction`
  icon buttons. It draws the loading and empty states, so pass `isLoading` and
  `isEmpty` instead of returning early. Creating and editing happen in a
  `FormDialog`, which stays open with the entered values when the request
  fails. For a request that `useAcceptedMutation` tracks, use
  `FormDialogFrame`, the same dialog with the pending state passed in. An edit
  sends only what the user changed (`changedFields` in `lib/changed-fields.ts`),
  so it can't undo someone else's change to another field. Hide actions the user lacks
  permission for; disable an action the resource's state rules out, and let its
  `title` say what to do first.
- **Sections.** Show a page's sections as cards, or as tabs when there are too
  many. Don't put them behind something that expands and pushes the rest of the
  page down.
- **Password managers.** They take a field called "name" next to an SSH key for
  a login. Spread `noAutofill` from `components/ui/input.tsx` on the other
  fields of such a form.
- **Labels and annotations.** Everything that can be labeled uses
  `components/metadata/`: `MetadataCard` on a detail page, `MetadataRowAction`
  where a list has no detail page, `MetadataFields` with `useMetadataDraft` in a
  create or edit form, and `LabelBadges` under a name. `useLabeledResourceList`
  adds the filter to a list, and `useLabelSelection` labels several rows at
  once. `metadataTargets` says how each kind is updated and
  authorized: add a new kind there. Labels come first, and each group says in its info icon
  what it is for. Without `label:manage` labels are read-only. The keys and values
  that a label field suggests come from
  `GET /api/{organizations,projects}/{id}/label-keys`, which also says which keys
  are locked and which ones access rules read. `LabelLocksCard` locks and unlocks them.
- **Dialog layout.** A dialog should fit a 1280×720 window without scrolling.
  Give a form with more than about six fields a wider dialog (`size="lg"` or
  `"xl"` on `FormDialog` or `DialogContent`) and lay its fields out in columns
  that collapse on phones (`grid gap-4 sm:grid-cols-2`). When that isn't enough,
  use tabs, as `create-vm-dialog.tsx` does: everything required goes on the
  first tab, and a rejected submit switches to the tab with the problem and
  focuses the field. Forms built on `DialogForm` (`FormDialog` is one) keep
  the title and buttons in view and scroll only the fields when the window is
  too short. `e2e/create-dialogs.spec.ts` checks the larger forms.
- **Help text.** An explanation goes behind an info icon beside the label or
  title, as the `info` of `Field`, `CheckboxField`, `FormDialog`, `DialogTitle`,
  `CardTitle`, or `PageHeader`; use `WithInfo` or `InfoTip`
  (`components/ui/info-tip.tsx`) elsewhere. Only a few words, about 45
  characters, may stay on the page as a `hint` or `description`. Text that people
  must not miss stays on the page whatever its length: errors and warnings, what
  state something is in, why a control is disabled, what a destructive action
  does, instructions for the next step, and a limit or side effect that would
  surprise someone who didn't open the icon. Write either kind in plain words,
  as short as the facts allow.
- **Form controls.** Use `Input`, `Textarea`, and `NativeSelect`. Reach for the
  Radix `Select` only when an option needs more than text.
- **Buttons.** `Button` already spaces its icon, so icons take no margin.
  Button labels are in title case, and the verb for making a resource is
  "Create".
- **Feedback.** Confirm destructive actions with `confirmAction`, never
  `window.confirm`. Turn errors into text with `errorMessage`, and dates with
  `lib/format-time.ts`.

The most involved pieces:

- **Graphics console** (`components/vms/vnc-display.tsx` + `lib/hooks/use-vnc.ts`):
  noVNC (`@novnc/novnc`) rendering a VM's framebuffer in the Display tab. Two
  steps, like sandbox exec: POST mints a session, then the returned
  `websocketPath` is opened and — after the server's `{"type":"ready"}` — the
  **live WebSocket** is handed to `RFB`. Passing the socket rather than a URL is
  what lets that handshake gate exist; given a URL, noVNC would emit the RFB
  version string before the agent's end of the relay existed and stall with no
  error. noVNC touches `document` at module scope, so it is imported inside the
  effect and the component is loaded through `next/dynamic` with `ssr: false`.
- **Terminals** (`components/terminal/`): `console-terminal.tsx` drives xterm.js
  for the VM serial console through `lib/hooks/use-console.ts`. The shared
  `guest-terminal.tsx` and `lib/hooks/use-guest-exec.ts` implement VM and sandbox
  guest execution. `components/vms/vm-detail-page.tsx` loads the shared terminal
  for VMs; `sandbox-terminal.tsx` wraps it for sandboxes.
  Sockets are opened same-origin (`wss://<host>/api/vms/{id}/console`, or the
  `websocketPath` returned by `/api/vms/{id}/exec` or
  `/api/sandboxes/{id}/exec`). The hooks memoize callbacks by ref so 5-second
  polling re-renders don't tear down live sockets.
- **Agent page** (`components/agents/host-drawing.tsx`): one outline of the
  host instead of cards. `host-capacity.tsx` draws a square for each core and a
  few gibibytes; `host-ports.tsx` puts the network ports from the agent's
  `networkPorts` on the bottom edge. `host-model.ts` holds the arithmetic and
  the wording. Workloads fill the squares in list order, which says how much
  each takes, not which cores it runs on.
- **Overview dashboard** (`components/overview/`): hand-rolled capacity/
  health charts — there is deliberately no chart library dependency.
- **Workload identity** (`components/workload-identity/`): what machines may act
  in the organization, for whoever has `iam:readPolicy` on it.
  `identity-list.tsx` lists them by what they have (access, only a certificate,
  neither) with the picked one's details beside it, or in its place on a phone.
  `issuers.tsx` is the second tab: the organization's certificate authority, and
  for system administrators SPIRE and each host's guests.
  `connect-workload-dialog.tsx` makes a service account, gives it a SPIFFE ID and
  a role last, and goes on from the step that failed when it is submitted again.
- **Policies** (`components/policies/`): who may do what. `policy-editor.tsx`
  keeps one draft that the form and the file both edit; `policy-file.ts` reads
  and writes the YAML of policy files (#2040). A name in the file that the
  form's lists don't have goes to `POST /api/policies/lookup`.
  `policy-summary.tsx` shows the server's preview before saving. Anything that a
  policy can cover shows `PlaceAccess`: on its Access tab, on its page, or from
  `AccessAction` in its row when it has no page. `PoliciesAction` and
  `PolicyReach` show the policies that reach a person, a group or a machine.
  Policies written in Cedar are the older `components/iam/`, under Access,
  Custom Policies.
- **Project integrations and governance** (`components/project-integrations/`,
  `components/governance/`): one component per section, over the query hooks in
  `use-project-integrations.ts` and `use-governance.ts`. "Who can?" gets its
  resource names from the lists the viewer can read and falls back to IDs.

## Authentication flow

The root server layout loads session, organization, and project bootstrap data
at request time and seeds the provider/query caches. If a server-side API URL
is unavailable, `providers/auth-provider.tsx` falls back to probing
`GET /auth/session` on mount. It exposes
`user` / `login` / `register` / `logout`. WebAuthn ceremonies live in
`lib/webauthn/client.ts`, which implements all three passkey flows
(register, login, claim) against the `/auth/*` endpoints, handling
base64url ↔ ArrayBuffer conversion. Logout honors an optional `sloUrl` in the
response: OIDC-established sessions get a full navigation to the IdP's
RP-initiated logout.

Route guarding is client-side (the dashboard layout redirect); admin-only UI
keys off `user.isSystemAdmin`, which the server works out from the policies that
make people system admins. There is no unauthenticated mode: every
environment, development included, goes through the same passkey flows.

## Build and deployment

- `next.config.ts` sets `output: "standalone"` and bakes build identity into
  the bundle (`NEXT_PUBLIC_APP_VERSION`, `NEXT_PUBLIC_GIT_SHA`, rendered in
  the sidebar via `lib/version.ts`). Security headers are set here; HSTS is
  added at runtime by `src/proxy.ts`, gated on `X-Forwarded-Proto`.
- Anything an operator must be able to change **without rebuilding** cannot live
  in `next.config.ts` — `NEXT_PUBLIC_*` values are inlined into the bundle at
  build time, and deployments run a prebuilt image. Such settings are read per
  request in `src/proxy.ts` instead: `STRATO_API_URL` for same-origin API
  proxying and server bootstrap, and `STRATO_GRAVATAR_ENABLED` (default on),
  which the proxy
  publishes to the browser on a non-`httpOnly` `strato_gravatar` cookie that
  `components/ui/user-avatar.tsx` reads. Disabling it stops the UI from sending
  any email hash to gravatar.com and falls back to initials avatars.
- **Dev**: `rewrites()` (development only) proxy the control-plane prefixes
  to `NEXT_PUBLIC_API_URL` (default `http://localhost:8080`), which is what
  makes `bun run dev` work against a natively running control plane.
- **Deployed**: `control-plane/web/Dockerfile` builds with Bun and runs the
  standalone server on Node as a non-root user. In the compose deployment,
  `deploy/compose/nginx.conf` splits traffic: `/api/`, `/auth/`, `/oauth/`
  (the CLI's OAuth device grant), `/agent/`, `/health`, `/organizations/`,
  and `/ssf/` (the Shared Signals receiver) go to the control plane (with
  hour-long read timeouts for the WebSockets), everything else to the
  frontend.
- **Tailwind v4** is configured CSS-first: no `tailwind.config`; the theme
  lives in `app/globals.css` via `@theme`, processed by
  `@tailwindcss/postcss`.

## Linting and testing

ESLint 9 flat config extends `eslint-config-next` (`bun run lint`);
TypeScript is strict with the `@/*` path alias. Vitest and Testing Library
cover hooks, providers, routing helpers, and components (`bun run test`).
Playwright exercises critical browser navigation against a deterministic mock
control plane (`bun run test:e2e`). CI enforces unit tests, browser smoke tests,
lint, and the production build.

## Guest configuration editor

The VM overview includes a guest-configuration card gated by backend
`vm:configureGuest` checks. Desired file contents appear only inside the privileged
JSON editor, not in status summaries. A dirty editor survives polling and keeps
its request identity after an ambiguous response, so retrying cannot create a
second mutation. A synchronous no-op does not register a convergence watcher.

The card consumes server comparisons of desired and observed facts.
Unknown, stale, disconnected, deferred and failed states remain distinct; a named
failed item never makes every unobserved item a failure. Polling can update a
same-generation success to failure without overwriting the dirty editor. Changing
the VM resets its editor. Operation-based watching requires real guest read-back,
and the failed-state retry button requests a new generation explicitly.
The CLI equivalents are `strato vm guest-config get`, `set --file config.json`,
and `clear`, with `--no-wait` on mutations and `set --retry` for terminal failure.
Table output separates desired/observed/state and excludes file contents;
JSON config export is a deliberate privileged read. CLI input uses the shared
validator before sending the generated API request.
