import { spawn } from 'node:child_process'
import { setTimeout as sleep } from 'node:timers/promises'

import type { PlatformAPI } from '@textshq/platform-sdk'

import type { NativeMacPermissionAuthStatus, NativeMacPermissionAuthType } from '../IMessage/lib'
import { REQUIRES_FULL_DISK_ACCESS, SUPPORTS_PER_APP_CONTROL } from '../common-constants'

type AuthApi = Pick<PlatformAPI, 'getAsset'>

export const DATA_AUTHORIZATION_REQUIREMENT = REQUIRES_FULL_DISK_ACCESS ? 'full-disk-access' : 'messages-data'
export const AUTHORIZATION_REQUIREMENTS = ['accessibility', 'contacts', DATA_AUTHORIZATION_REQUIREMENT] as const

// `automation` is not a preflight requirement: only the OSA fast path for sending
// uses it, and sends fall back to UI automation without it. It remains a valid
// target for `authorize` and is included when running `authorize all`.
const AUTHORIZABLE_PERMISSIONS = [...AUTHORIZATION_REQUIREMENTS, 'automation'] as const
export const AUTHORIZATION_TARGETS = ['all', ...AUTHORIZABLE_PERMISSIONS] as const

export type CliAuthorizationRequirement = typeof AUTHORIZATION_REQUIREMENTS[number]
type CliAuthorizablePermission = typeof AUTHORIZABLE_PERMISSIONS[number]
type CliAuthorizationTarget = typeof AUTHORIZATION_TARGETS[number]
type CliAuthorizationStatusKey = CliAuthorizablePermission | 'messages-app-setup'

type CliAuthorizationStatus = {
  key: CliAuthorizationStatusKey
  title: string
  authorized: boolean
  detail: string
}

type ProxiedAuthMethod =
  | 'askForAccessibilityAccess'
  | 'askForAutomationAccess'
  | 'askForContactsAccess'
  | 'askForFullDiskAccess'
  | 'askForMessagesDirAccess'
  | 'canAccessMessagesDir'
  | 'confirmUNCPrompt'
  | 'getPermissionLabels'
  | 'getAccessibilityAuthStatus'
  | 'getContactsAuthStatus'
  | 'getFullDiskAccessAuthStatus'
  | 'getAutomationAuthStatus'
  | 'isMessagesAppSetup'
  | 'startSysPrefsOnboarding'
  | 'stopSysPrefsOnboarding'

const statusTitles: Record<CliAuthorizationStatusKey, string> = {
  accessibility: 'Accessibility',
  contacts: 'Contacts',
  'full-disk-access': 'Full Disk Access',
  'messages-data': 'Messages Data',
  automation: 'Automation',
  'messages-app-setup': 'Messages.app Setup',
}

type Deps = { api: AuthApi, getStatusTitles: () => Promise<Record<CliAuthorizationStatusKey, string>> }

async function loadDeps(api: AuthApi): Promise<Deps> {
  let titles: Promise<Record<CliAuthorizationStatusKey, string>> | undefined
  const deps: Deps = {
    api,
    // Status titles, using System Settings' localized names for the macOS permissions. Fetched once per run.
    getStatusTitles: () => {
      titles ??= callProxied<Partial<Record<NativeMacPermissionAuthType, string>>>(deps, 'getPermissionLabels')
        // A display label must not fail the permission check (e.g. an older native addon without this export).
        .catch(() => ({}))
        .then(labels => ({ ...statusTitles, ...labels }))
      return titles
    },
  }
  return deps
}

async function callProxied<T>({ api }: Deps, method: ProxiedAuthMethod): Promise<T> {
  const response = await api.getAsset?.(undefined, 'proxied', method)
  return JSON.parse(response as string) as T
}

function parseTarget(value: string | undefined): CliAuthorizationTarget {
  const target = (value ?? 'all').trim() || 'all'
  if ((AUTHORIZATION_TARGETS as readonly string[]).includes(target)) return target as CliAuthorizationTarget
  throw new Error(`unknown authorization target "${target}".\nusage: authorize [${AUTHORIZATION_TARGETS.join('|')}]`)
}

const makeStatus = (
  key: CliAuthorizationStatusKey,
  authorized: boolean,
  detail: string,
  title: string,
): CliAuthorizationStatus => ({ key, title, authorized, detail })

const findStatus = (statuses: readonly CliAuthorizationStatus[], key: CliAuthorizationStatusKey) =>
  statuses.find(s => s.key === key)

const formatStatusLine = (status: CliAuthorizationStatus) =>
  `  ${status.authorized ? '[ok]' : '[ ]'} ${status.title} - ${status.detail}`

async function pollForAuthorization(
  deps: Deps,
  authType: NativeMacPermissionAuthType,
  durationMs = 120_000,
  intervalMs = 250,
): Promise<boolean> {
  const deadline = Date.now() + durationMs
  do {
    if (await getAuthStatus(deps, authType) === 'authorized') return true
    if (Date.now() >= deadline) return false
    await sleep(intervalMs)
  } while (true)
}

const automationSettingsHint = (title: string) => `Enable Messages under your current Terminal app in System Settings > Privacy & Security > ${title}.`

async function getAuthStatus(deps: Deps, authType: NativeMacPermissionAuthType): Promise<NativeMacPermissionAuthStatus> {
  const methods = {
    accessibility: 'getAccessibilityAuthStatus',
    contacts: 'getContactsAuthStatus',
    'full-disk-access': 'getFullDiskAccessAuthStatus',
    automation: 'getAutomationAuthStatus',
  } as const satisfies Record<NativeMacPermissionAuthType, ProxiedAuthMethod>
  return callProxied<NativeMacPermissionAuthStatus>(deps, methods[authType])
}

async function getAuthorizationStatuses(
  deps: Deps,
  only?: readonly CliAuthorizationStatusKey[],
): Promise<CliAuthorizationStatus[]> {
  const wants = (key: CliAuthorizationStatusKey) => !only || only.includes(key)
  const [axStatus, titles, contactsStatus, fullDiskAccessStatus, messagesDirOk, automationAuthStatus] = await Promise.all([
    wants('accessibility') ? getAuthStatus(deps, 'accessibility') : undefined,
    // Only the macOS permissions have System Settings names; skip the lookup when none is wanted.
    (['accessibility', 'contacts', 'full-disk-access', 'automation'] as const).some(wants) ? deps.getStatusTitles() : statusTitles,
    wants('contacts') ? getAuthStatus(deps, 'contacts') : undefined,
    wants('full-disk-access') || (REQUIRES_FULL_DISK_ACCESS && wants('messages-app-setup')) ? getAuthStatus(deps, 'full-disk-access') : undefined,
    wants('messages-data') || (!REQUIRES_FULL_DISK_ACCESS && wants('messages-app-setup')) ? callProxied<boolean>(deps, 'canAccessMessagesDir') : false,
    wants('automation') ? getAuthStatus(deps, 'automation') : undefined,
  ])

  const status = (key: CliAuthorizationStatusKey, authorized: boolean, detail: string) => makeStatus(key, authorized, detail, titles[key])
  const statuses: CliAuthorizationStatus[] = []

  if (wants('accessibility')) {
    const ok = axStatus === 'authorized'
    statuses.push(status(
      'accessibility',
      ok,
      ok ? 'Your current Terminal app can control Messages.app.'
        : `Enable your current Terminal app in System Settings > Privacy & Security > ${titles.accessibility}.`,
    ))
  }

  if (wants('contacts')) {
    const ok = contactsStatus === 'authorized'
    statuses.push(status(
      'contacts',
      ok,
      ok ? 'Contacts lookups are available.'
        : 'Allow Contacts access if you want contact-name lookups from the CLI.',
    ))
  }

  if (wants('full-disk-access')) {
    const ok = fullDiskAccessStatus === 'authorized'
    statuses.push(status(
      'full-disk-access',
      ok,
      ok ? 'The CLI can read protected Messages settings.'
        : `Enable your current Terminal app in System Settings > Privacy & Security > ${titles['full-disk-access']}.`,
    ))
  }

  if (wants('messages-data')) {
    const detail = messagesDirOk ? 'The CLI can read your local Messages data.' : 'The CLI cannot read ~/Library/Messages yet.'
    statuses.push(status('messages-data', messagesDirOk, detail))
  }

  if (wants('automation')) {
    // macOS reports "not determined" both before the first prompt and whenever
    // Messages.app is not running, so only `denied` means the prompt cannot help.
    let detail = 'Not yet granted.'
    if (automationAuthStatus === 'authorized') detail = 'Apple Events access to Messages.app is available.'
    else if (automationAuthStatus === 'denied') detail = `Automation was denied. ${automationSettingsHint(titles.automation)}`
    statuses.push(status('automation', automationAuthStatus === 'authorized', detail))
  }

  if (wants('messages-app-setup')) {
    const authorized = REQUIRES_FULL_DISK_ACCESS ? fullDiskAccessStatus === 'authorized' : messagesDirOk
    const setup = authorized && await callProxied<boolean>(deps, 'isMessagesAppSetup').catch(() => false)
    let detail = 'Open Messages.app and finish account setup before connecting.'
    if (!authorized) detail = `Grant ${titles[DATA_AUTHORIZATION_REQUIREMENT]} first to verify whether Messages.app is set up.`
    else if (setup) detail = 'Messages.app appears ready to use.'
    statuses.push(status('messages-app-setup', setup, detail))
  }

  return statuses
}

export async function runPreflightAuthCheck(
  commandName: string,
  requirements: readonly CliAuthorizationRequirement[],
  api: AuthApi,
): Promise<void> {
  const deps = await loadDeps(api)
  const statuses = await getAuthorizationStatuses(deps, requirements)
  for (const requirement of requirements) {
    const status = findStatus(statuses, requirement)!
    if (status.authorized) continue
    console.log(`"${commandName}" needs ${status.title} access. Requesting...`)
    await authorizeRequirement(requirement, deps)
    const [updated] = await getAuthorizationStatuses(deps, [requirement])
    if (!updated.authorized) throw new Error(`${updated.title} was not granted. ${updated.detail}`)
  }
  if (requirements.includes('full-disk-access') && !await callProxied<boolean>(deps, 'canAccessMessagesDir')) {
    throw new Error('Full Disk Access is enabled, but the Messages database is unavailable. Open Messages.app and finish setup, then restart your Terminal app if needed.')
  }
}

const openSystemSecurityPrefs = (prefPath: string) =>
  spawn('open', [`x-apple.systempreferences:com.apple.preference.security?${prefPath}`], { stdio: 'ignore' })

// Mirrors src/auth/index.tsx: `askForAccessibilityAccess()` is unreliable on
// modern macOS (the system prompt often never appears), so we open Privacy &
// Security → Accessibility directly and let the Swift onboarding helper nudge
// the user through toggling the app.
async function authorizeAccessibility(deps: Deps) {
  if (SUPPORTS_PER_APP_CONTROL) {
    await callProxied<void>(deps, 'askForAccessibilityAccess')
  } else {
    openSystemSecurityPrefs('Privacy_Accessibility')
    void callProxied<void>(deps, 'startSysPrefsOnboarding').catch(() => undefined)
  }
  try {
    await pollForAuthorization(deps, 'accessibility')
  } finally {
    void callProxied<void>(deps, 'stopSysPrefsOnboarding').catch(() => undefined)
  }
}

async function authorizeContacts(deps: Deps) {
  await callProxied<void>(deps, 'askForContactsAccess').catch(() => undefined)
  await pollForAuthorization(deps, 'contacts', 2_000)
}

async function authorizeFullDiskAccess(deps: Deps) {
  await callProxied<void>(deps, 'askForFullDiskAccess')
  await pollForAuthorization(deps, 'full-disk-access')
}

async function authorizeMessagesData(deps: Deps) {
  try {
    await callProxied<void>(deps, 'askForMessagesDirAccess')
  } catch (error) {
    console.log(`  note: Messages Data prompt failed: ${String(error)}`)
  }

  if (!await callProxied<boolean>(deps, 'canAccessMessagesDir')) {
    console.log('  note: Opening Full Disk Access as a fallback.')
    await callProxied<void>(deps, 'askForFullDiskAccess')
  }
}

// Mirrors src/auth/index.tsx: once Automation is denied macOS will not prompt
// again, so send the user to Privacy & Security → Automation instead.
async function authorizeAutomation(deps: Deps) {
  if (await getAuthStatus(deps, 'automation') !== 'denied') {
    if (await getAuthStatus(deps, 'accessibility') === 'authorized') {
      void callProxied<void>(deps, 'confirmUNCPrompt').catch(error => {
        console.log(`  note: Could not auto-confirm the automation prompt: ${String(error)}`)
      })
    }
    try {
      await callProxied<void>(deps, 'askForAutomationAccess')
    } catch (error) {
      console.log(`  note: Automation prompt failed: ${String(error)}`)
    }
  }

  if (await getAuthStatus(deps, 'automation') === 'denied') {
    console.log(`  note: Opening System Settings. ${automationSettingsHint((await deps.getStatusTitles()).automation)}`)
    openSystemSecurityPrefs('Privacy_Automation')
    await pollForAuthorization(deps, 'automation')
  }
}

async function authorizeRequirement(requirement: CliAuthorizablePermission, deps: Deps) {
  switch (requirement) {
    case 'accessibility': await authorizeAccessibility(deps); return
    case 'contacts': await authorizeContacts(deps); return
    case 'messages-data': await authorizeMessagesData(deps); return
    case 'full-disk-access': await authorizeFullDiskAccess(deps); return
    case 'automation': await authorizeAutomation(deps)
    // no default
  }
}

function resolveTarget(target: CliAuthorizationTarget): {
  checkable: readonly CliAuthorizablePermission[]
  printKeys: readonly CliAuthorizationStatusKey[]
} {
  switch (target) {
    case 'all': return { checkable: AUTHORIZABLE_PERMISSIONS, printKeys: [...AUTHORIZABLE_PERMISSIONS, 'messages-app-setup'] }
    case 'full-disk-access': return { checkable: [target], printKeys: [target, 'messages-app-setup'] }
    default: return { checkable: [target], printKeys: [target] }
  }
}

// Refresh setup readiness after either form of data access is granted.
const keysImpactedBy = (requirement: CliAuthorizablePermission): readonly CliAuthorizationStatusKey[] => {
  if (requirement === 'full-disk-access' || requirement === 'messages-data') return [requirement, 'messages-app-setup']
  return [requirement]
}

export async function runAuthorizationFlow(
  rawTarget: string | undefined,
  api: AuthApi,
): Promise<void> {
  const { checkable, printKeys } = resolveTarget(parseTarget(rawTarget))
  const printStatuses = (statuses: CliAuthorizationStatus[]) =>
    statuses.forEach(s => console.log(formatStatusLine(s)))

  const deps = await loadDeps(api)

  const fetched = await getAuthorizationStatuses(deps, printKeys)
  let statuses: CliAuthorizationStatus[] = printKeys.map(k => findStatus(fetched, k)!)

  console.log('Current authorization status:')
  printStatuses(statuses)

  const applyUpdates = (updates: CliAuthorizationStatus[]) => {
    statuses = statuses.map(s => findStatus(updates, s.key) ?? s)
  }

  for (const requirement of checkable) {
    const status = findStatus(statuses, requirement)!
    if (status.authorized) continue

    console.log(`\nRequesting ${status.title}...`)
    await authorizeRequirement(requirement, deps)

    const refresh = keysImpactedBy(requirement).filter(k => printKeys.includes(k))
    applyUpdates(await getAuthorizationStatuses(deps, refresh))
    const updated = findStatus(statuses, requirement)!
    console.log(formatStatusLine(updated))
    if (!updated.authorized) break
  }

  console.log('\nFinal authorization status:')
  printStatuses(statuses)

  const missing = checkable.filter(r => !findStatus(statuses, r)?.authorized)
  if (missing.length) throw new Error(`Authorization incomplete. Missing: ${missing.join(', ')}`)
  if (printKeys.includes('messages-app-setup') && !findStatus(statuses, 'messages-app-setup')?.authorized) {
    const access = REQUIRES_FULL_DISK_ACCESS ? 'Full Disk Access is enabled' : 'Messages Data is accessible'
    throw new Error(`${access}, but Messages.app setup could not be verified. Open Messages.app and finish setup, then restart your Terminal app if needed.`)
  }
}
