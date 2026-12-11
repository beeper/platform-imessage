type Auth = typeof import('./auth')
type AuthApi = Parameters<Auth['runAuthorizationFlow']>[1]

let spawn: jest.Mock

function loadAuth(requiresFullDiskAccess: boolean): Auth {
  let auth!: Auth
  spawn = jest.fn()
  jest.isolateModules(() => {
    jest.doMock('../common-constants', () => ({ REQUIRES_FULL_DISK_ACCESS: requiresFullDiskAccess }))
    // Requesting Accessibility or denied Automation opens System Settings.
    jest.doMock('node:child_process', () => ({ spawn }))
    auth = jest.requireActual<Auth>('./auth')
  })
  return auth
}

let auth: Auth

type AuthStatus = 'authorized' | 'denied' | 'not determined'

function makeAPI({ authorized = false, grantAccess = true, databaseReady = true, folderAccess = true, grantFolderAccess = true, labelUnavailable = false, accessibilityAuthorized = true, automation = 'authorized' as AuthStatus, grantAutomation = true } = {}) {
  let fullDiskAccess = authorized
  let messagesAccess = folderAccess
  let automationStatus = automation
  const calls: string[] = []
  const api = {
    getAsset: async (_options: unknown, _path: string, method: string) => {
      calls.push(method)
      switch (method) {
        case 'getFullDiskAccessAuthStatus': return JSON.stringify(fullDiskAccess ? 'authorized' : 'denied')
        case 'getAccessibilityPermissionLabel':
          if (labelUnavailable) throw new Error('unknown method')
          return JSON.stringify('Test permission label')
        case 'getContactsPermissionLabel': return JSON.stringify('Test contacts label')
        // Labels the native addon cannot resolve fall back to English.
        case 'getFullDiskAccessPermissionLabel':
        case 'getAutomationPermissionLabel': throw new Error('unknown method')
        case 'getAccessibilityAuthStatus': return JSON.stringify(accessibilityAuthorized ? 'authorized' : 'denied')
        case 'getContactsAuthStatus': return JSON.stringify('authorized')
        case 'askForFullDiskAccess':
          fullDiskAccess = grantAccess
          return 'null'
        case 'askForMessagesDirAccess':
          messagesAccess = grantFolderAccess
          return 'null'
        case 'canAccessMessagesDir':
        case 'isMessagesAppSetup': return JSON.stringify(databaseReady && (messagesAccess || fullDiskAccess))
        case 'getAutomationAuthStatus': return JSON.stringify(automationStatus)
        case 'askForAutomationAccess':
          if (automationStatus === 'denied') throw new Error('Not authorized to send Apple events to Messages.')
          automationStatus = grantAutomation ? 'authorized' : 'denied'
          if (!grantAutomation) throw new Error('Not authorized to send Apple events to Messages.')
          return 'true'
        case 'confirmUNCPrompt': return 'null'
        default: throw new Error(`Unexpected authorization method: ${method}`)
      }
    },
  } as unknown as AuthApi
  const grantAutomationInSettings = () => { automationStatus = 'authorized' }
  return { api, calls, grantAutomationInSettings }
}

beforeEach(() => {
  auth = loadAuth(true)
  jest.spyOn(console, 'log').mockImplementation(() => {})
})

afterEach(() => {
  jest.restoreAllMocks()
})

test('prints the accessibility permission label returned by Swift', async () => {
  await auth.runAuthorizationFlow('accessibility', makeAPI().api)
  expect(console.log).toHaveBeenCalledWith('  [ok] Test permission label - Your current Terminal app can control Messages.app.')
})

test('falls back to "Accessibility" when the native addon cannot return the label', async () => {
  const { api } = makeAPI({ labelUnavailable: true })
  await auth.runPreflightAuthCheck('send', ['accessibility'], api)
  await auth.runAuthorizationFlow('accessibility', api)
  expect(console.log).toHaveBeenCalledWith('  [ok] Accessibility - Your current Terminal app can control Messages.app.')
})

test('names the Swift label in the instructions when accessibility is denied', async () => {
  const { api } = makeAPI({ accessibilityAuthorized: false })
  // Expire the authorization poll on its first check.
  jest.spyOn(Date, 'now').mockReturnValueOnce(0).mockReturnValue(120_000)
  await expect(auth.runAuthorizationFlow('accessibility', api)).rejects.toThrow('Authorization incomplete. Missing: accessibility')
  expect(console.log).toHaveBeenCalledWith('\nRequesting Test permission label...')
  expect(console.log).toHaveBeenCalledWith('  [ ] Test permission label - Enable your current Terminal app in System Settings > Privacy & Security > Test permission label.')
})

test('requires FDA even when folder access already makes the database readable', async () => {
  const { api, calls } = makeAPI()

  await auth.runPreflightAuthCheck('threads', [auth.DATA_AUTHORIZATION_REQUIREMENT], api)

  expect(calls.filter(method => method.startsWith('askFor'))).toEqual(['askForFullDiskAccess'])
  expect(calls.indexOf('canAccessMessagesDir')).toBeGreaterThan(calls.indexOf('askForFullDiskAccess'))
})

test('reports an unreadable database without requesting more permissions when FDA is granted', async () => {
  const { api, calls } = makeAPI({ authorized: true, databaseReady: false })

  await expect(auth.runPreflightAuthCheck('threads', [auth.DATA_AUTHORIZATION_REQUIREMENT], api))
    .rejects.toThrow('Full Disk Access is enabled, but the Messages database is unavailable')

  expect(calls.filter(method => method.startsWith('askFor'))).toEqual([])
})

test('stops before database access when FDA is denied', async () => {
  const { api, calls } = makeAPI({ grantAccess: false })
  jest.spyOn(Date, 'now').mockReturnValueOnce(0).mockReturnValue(120_000)

  await expect(auth.runPreflightAuthCheck('threads', [auth.DATA_AUTHORIZATION_REQUIREMENT], api))
    .rejects.toThrow('Full Disk Access was not granted')

  expect(calls).not.toContain('canAccessMessagesDir')
})

test.each(['all', 'full-disk-access'])('refreshes Messages readiness after granting FDA through authorize %s', async target => {
  const { api, calls } = makeAPI()

  await auth.runAuthorizationFlow(target, api)

  expect(calls.indexOf('isMessagesAppSetup')).toBeGreaterThan(calls.indexOf('askForFullDiskAccess'))
  expect(calls).not.toContain('askForMessagesDirAccess')
  expect(console.log).toHaveBeenCalledWith('  [ok] Messages.app Setup - Messages.app appears ready to use.')
})

test('does not report setup success just because FDA is enabled', async () => {
  const { api } = makeAPI({ authorized: true, databaseReady: false })

  await expect(auth.runAuthorizationFlow('full-disk-access', api))
    .rejects.toThrow('Messages.app setup could not be verified')
})

test('macOS 27+ uses FDA authorization instead of messages-data', async () => {
  const { api, calls } = makeAPI()

  expect(auth.DATA_AUTHORIZATION_REQUIREMENT).toBe('full-disk-access')
  await expect(auth.runAuthorizationFlow('messages-data', api))
    .rejects.toThrow('usage: authorize [all|accessibility|contacts|full-disk-access|automation]')

  expect(calls).toEqual([])
})

describe('automation', () => {
  test('skips the prompt when Automation is already authorized', async () => {
    const { api, calls } = makeAPI()

    await auth.runAuthorizationFlow('automation', api)

    expect(calls).not.toContain('askForAutomationAccess')
    expect(spawn).not.toHaveBeenCalled()
    expect(console.log).toHaveBeenCalledWith('  [ok] Automation - Apple Events access to Messages.app is available.')
  })

  test('prompts and re-checks when Automation is not determined', async () => {
    const { api, calls } = makeAPI({ automation: 'not determined' })

    await auth.runAuthorizationFlow('automation', api)

    expect(calls.lastIndexOf('getAutomationAuthStatus')).toBeGreaterThan(calls.indexOf('askForAutomationAccess'))
    expect(spawn).not.toHaveBeenCalled()
    expect(console.log).toHaveBeenLastCalledWith('  [ok] Automation - Apple Events access to Messages.app is available.')
  })

  test('opens Automation settings instead of prompting when it was denied', async () => {
    const { api, calls, grantAutomationInSettings } = makeAPI({ automation: 'denied' })
    spawn.mockImplementation(grantAutomationInSettings)

    await auth.runAuthorizationFlow('automation', api)

    expect(calls).not.toContain('askForAutomationAccess')
    expect(spawn).toHaveBeenCalledWith('open', ['x-apple.systempreferences:com.apple.preference.security?Privacy_Automation'], { stdio: 'ignore' })
    expect(console.log).toHaveBeenLastCalledWith('  [ok] Automation - Apple Events access to Messages.app is available.')
  })

  test('opens Automation settings when the prompt is denied', async () => {
    const { api, calls } = makeAPI({ automation: 'not determined', grantAutomation: false })
    jest.spyOn(Date, 'now').mockReturnValueOnce(0).mockReturnValue(120_000)

    await auth.runAuthorizationFlow('automation', api)

    expect(calls).toContain('askForAutomationAccess')
    expect(spawn).toHaveBeenCalledWith('open', ['x-apple.systempreferences:com.apple.preference.security?Privacy_Automation'], { stdio: 'ignore' })
    expect(console.log).toHaveBeenLastCalledWith(expect.stringMatching(/^ {2}\[ \] Automation - Automation was denied\./))
  })
})

describe('macOS 26 and earlier', () => {
  beforeEach(() => {
    auth = loadAuth(false)
  })

  test('readable Messages data satisfies preflight without checking or requesting FDA', async () => {
    const { api, calls } = makeAPI()

    expect(auth.DATA_AUTHORIZATION_REQUIREMENT).toBe('messages-data')
    await auth.runPreflightAuthCheck('threads', [auth.DATA_AUTHORIZATION_REQUIREMENT], api)

    expect(calls).toEqual(['canAccessMessagesDir'])
  })

  test('preflight requests the Messages folder when access is missing', async () => {
    const { api, calls } = makeAPI({ folderAccess: false })

    await auth.runPreflightAuthCheck('threads', [auth.DATA_AUTHORIZATION_REQUIREMENT], api)

    expect(calls.filter(method => method.startsWith('askFor'))).toEqual(['askForMessagesDirAccess'])
    expect(calls).not.toContain('getFullDiskAccessAuthStatus')
  })

  test('falls back to FDA if folder authorization does not grant access', async () => {
    const { api, calls } = makeAPI({ folderAccess: false, grantFolderAccess: false })

    await auth.runPreflightAuthCheck('threads', [auth.DATA_AUTHORIZATION_REQUIREMENT], api)

    expect(calls.filter(method => method.startsWith('askFor'))).toEqual(['askForMessagesDirAccess', 'askForFullDiskAccess'])
  })

  test('fails if neither folder access nor the FDA fallback makes the database readable', async () => {
    const { api } = makeAPI({ folderAccess: false, grantFolderAccess: false, grantAccess: false })

    await expect(auth.runPreflightAuthCheck('threads', [auth.DATA_AUTHORIZATION_REQUIREMENT], api))
      .rejects.toThrow('Messages Data was not granted')
  })

  test.each(['all', 'messages-data'])('authorize %s accepts folder access without FDA', async target => {
    const { api, calls } = makeAPI({ folderAccess: false })

    await auth.runAuthorizationFlow(target, api)

    expect(calls).toContain('askForMessagesDirAccess')
    expect(calls).not.toContain('getFullDiskAccessAuthStatus')
    expect(calls).not.toContain('askForFullDiskAccess')
    if (target === 'all') {
      expect(calls.lastIndexOf('isMessagesAppSetup')).toBeGreaterThan(calls.indexOf('askForMessagesDirAccess'))
      expect(console.log).toHaveBeenCalledWith('  [ok] Messages.app Setup - Messages.app appears ready to use.')
    }
  })
})

test('uses the System Settings labels for the other permissions', async () => {
  await auth.runAuthorizationFlow('contacts', makeAPI().api)
  expect(console.log).toHaveBeenCalledWith('  [ok] Test contacts label - Contacts lookups are available.')
})
