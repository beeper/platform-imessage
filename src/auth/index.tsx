import path from 'path'
import url from 'url'
import React, { useState, useEffect, useRef, useCallback } from 'react'
import cn from 'clsx'
import { AuthProps, texts } from '@textshq/platform-sdk'
import type PAPI from '../api'
import type { NativeMacPermissionAuthStatus, NativeMacPermissionAuthType, NativeMacSetupLabel } from '../IMessage/lib'

import { BINARIES_DIR_PATH, IS_BIG_SUR_OR_UP, IS_VENTURA_OR_UP, MIN_MACOS_VERSION_ERROR, REQUIRES_FULL_DISK_ACCESS, SUPPORTS_PER_APP_CONTROL } from '../common-constants'
import useAsync from './use-async'

const sleep = (ms: number) => new Promise(resolve => { setTimeout(resolve, ms) })

const sysPrefsAppName = IS_VENTURA_OR_UP ? 'System Settings' : 'System Preferences'

const staticPrefix = url.pathToFileURL(BINARIES_DIR_PATH).href
const cssPath = path.join(staticPrefix, 'imessage-auth.css')

const openSecuritySystemPrefs = (prefPath: string) => {
  window.open('x-apple.systempreferences:com.apple.preference.security?' + prefPath)
}

const openContactsPrefs = () => { openSecuritySystemPrefs('Privacy_Contacts') }

const openAXPrefs = () => { openSecuritySystemPrefs('Privacy_Accessibility') }

const openAutomationPrefs = () => { openSecuritySystemPrefs('Privacy_Automation') }

type CallProxiedFn = <ReturnType>(fnName: keyof PAPI['proxiedAuthFns']) => Promise<ReturnType>
type Props = AuthProps & {
  callProxiedFn: CallProxiedFn
  open?: boolean
}

const proxiedAuthStatusFns = {
  accessibility: 'getAccessibilityAuthStatus',
  contacts: 'getContactsAuthStatus',
  'full-disk-access': 'getFullDiskAccessAuthStatus',
  automation: 'getAutomationAuthStatus',
} satisfies Record<NativeMacPermissionAuthType, keyof PAPI['proxiedAuthFns']>

const useMacPermission = (callProxiedFn: CallProxiedFn, authType: NativeMacPermissionAuthType | 'messages-data') => {
  const isAuthorized = useCallback(
    () => (authType === 'messages-data'
      ? callProxiedFn<boolean>('canAccessMessagesDir')
      : callProxiedFn<NativeMacPermissionAuthStatus>(proxiedAuthStatusFns[authType]).then(res => res === 'authorized')),
    [callProxiedFn, authType],
  )
  // Deduped: useAsync's immediate run and the poll below both check on mount,
  // and a persistent failure retries every second, so reporting every one of
  // them would bury the log it is meant to show up in.
  const lastReported = useRef<string>()
  const reportCheckFailure = useCallback((error: unknown) => {
    const message = String(error)
    if (lastReported.current === message) return
    lastReported.current = message
    texts.error(`imsg/auth: ${authType} permission check failed: ${message}`)
  }, [authType])
  const { execute: refreshAuthorization, value: authorized, pending, error } = useAsync(isAuthorized)
  // Not rethrown: the host can only read a render-phase throw as a crashed
  // tree, and this fires for causes as ordinary as Messages not being open.
  useEffect(() => {
    if (error) reportCheckFailure(error)
  }, [error, reportCheckFailure])
  useEffect(() => {
    window.addEventListener('focus', refreshAuthorization)
    return () => window.removeEventListener('focus', refreshAuthorization)
  }, [refreshAuthorization])
  useEffect(() => {
    let timeout: ReturnType<typeof setTimeout>
    let stopped = false
    async function checkIfAuthorized() {
      const nowAuthorized = await isAuthorized().catch(err => {
        reportCheckFailure(err)
        return false
      })
      if (stopped) return
      if (nowAuthorized) {
        refreshAuthorization()
      } else {
        timeout = setTimeout(checkIfAuthorized, 1_000)
      }
    }
    checkIfAuthorized()
    return () => {
      stopped = true
      clearTimeout(timeout)
    }
  }, [])
  console.log(authType, 'authorized', authorized)
  return { refreshAuthorization, authorized, pending }
}

const SetupMessagesSection: React.FC<{}> = () => (
  <details open>
    <summary><h4>Setup Messages.app</h4></summary>
    <div className="imessage-auth-well">
      <div>Messages.app isn't setup. Beeper requires Messages.app to be setup first to connect iMessage.</div>
      <br />
      <div>
        <button className="primary" onClick={() => window.open('imessage://')}>Open Messages.app</button>
      </div>
    </div>
  </details>
)

// const NotificationsIcon = (
//   <svg width="46" height="43" viewBox="0 0 46 43" fill="none">
//     <path d="M13.163 42.731C14.168 42.731 14.865 42.198 16.116 41.091L23.191 34.795H36.3571C42.4681 34.795 45.75 31.411 45.75 25.402V9.69299C45.75 3.68499 42.4681 0.300995 36.3571 0.300995H9.94299C3.83199 0.300995 0.549988 3.66399 0.549988 9.69299V25.403C0.549988 31.432 3.83199 34.795 9.94299 34.795H10.927V40.127C10.927 41.707 11.727 42.731 13.163 42.731V42.731ZM14.003 38.979V33.031C14.003 31.924 13.573 31.493 12.465 31.493H9.94299C5.79999 31.493 3.85303 29.381 3.85303 25.382V9.69299C3.85303 5.69399 5.79999 3.603 9.94299 3.603H36.3571C40.4791 3.603 42.447 5.69399 42.447 9.69299V25.382C42.447 29.381 40.4791 31.493 36.3571 31.493H23.068C21.92 31.493 21.345 31.657 20.566 32.457L14.004 38.979H14.003ZM23.15 21.239C24.134 21.239 24.709 20.686 24.73 19.619L25.016 8.791C25.036 7.766 24.216 6.966 23.129 6.966C22.022 6.966 21.243 7.746 21.263 8.771L21.53 19.619C21.55 20.665 22.125 21.239 23.15 21.239V21.239ZM23.15 27.904C24.34 27.904 25.365 26.981 25.365 25.771C25.365 24.582 24.36 23.659 23.15 23.659C21.94 23.659 20.935 24.603 20.935 25.771C20.935 26.961 21.961 27.904 23.15 27.904Z" fill="#EBA04F" />
//   </svg>
// )

const CompletedCheckIcon = (
  <svg width="1em" height="1em" viewBox="0 0 24 24" fill="none">
    <path d="M20.285 2L9 13.567L3.714 8.556L0 12.272L9 21L24 5.715L20.285 2Z" fill="white" />
  </svg>
)
const InfoIcon = (
  <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
    <path opacity="0.498" d="M6.10205 12.822C9.41205 12.822 12.1541 10.086 12.1541 6.76999C12.1541 3.45899 9.41195 0.71701 6.09595 0.71701C2.78595 0.71701 0.0489502 3.45899 0.0489502 6.76999C0.0489502 10.086 2.79105 12.822 6.10205 12.822ZM5.96704 7.98801C5.59204 7.98801 5.38696 7.807 5.38696 7.461V7.396C5.38696 6.84 5.70298 6.52901 6.13098 6.22501C6.65198 5.86701 6.90405 5.68 6.90405 5.293C6.90405 4.883 6.57598 4.59601 6.08398 4.59601C5.72098 4.59601 5.439 4.76601 5.229 5.10001L5.13501 5.229C5.07895 5.30847 5.0042 5.37292 4.91736 5.41669C4.83051 5.46046 4.73419 5.48222 4.63696 5.48001C4.57407 5.48135 4.51157 5.47005 4.45312 5.44678C4.39468 5.42351 4.34152 5.38875 4.29675 5.34454C4.25199 5.30034 4.21651 5.24757 4.1925 5.18942C4.1685 5.13127 4.15643 5.06892 4.15698 5.00601C4.15698 4.88901 4.17997 4.78899 4.21497 4.68399C4.40797 4.11499 5.11103 3.64099 6.16003 3.64099C7.24403 3.64099 8.15796 4.21501 8.15796 5.23401C8.15796 5.94401 7.76597 6.29401 7.16797 6.68201C6.76997 6.93901 6.55803 7.15001 6.53503 7.46701V7.53699C6.51803 7.78899 6.30104 7.98801 5.96704 7.98801V7.98801ZM5.95496 9.85199C5.56796 9.85199 5.23999 9.56399 5.23999 9.18399C5.23999 8.80299 5.56196 8.51001 5.95496 8.51001C6.35396 8.51001 6.67505 8.79699 6.67505 9.18399C6.67505 9.56999 6.34796 9.85199 5.95496 9.85199Z" fill="currentColor" />
  </svg>
)

type ChecklistItemProps = {
  title: string
  info: string
  subtitle?: string
  completed: boolean
  action: () => void | Promise<void>
  icon: React.ReactNode
  more: React.ReactNode
  showMore?: boolean
}

const ChecklistItem = ({
  icon,
  title,
  info,
  subtitle,
  completed,
  action,
  more,
  showMore,
  Tooltip,
  children,
}: ChecklistItemProps & { Tooltip: React.FC<any>, children: React.ReactNode }) => (
  <article>
    <div onClick={() => action()} className="main">
      {icon}
      <div className="title">
        {title}
        <Tooltip
          position="top"
          tip={false}
          maxWidth={420}
          content={info}
        >
          <span className="info-icon">{InfoIcon}</span>
        </Tooltip>
      </div>
      {subtitle && <div className="subtitle">{subtitle}</div>}
      <div className={cn('check', { completed })}>{completed && CompletedCheckIcon}</div>
    </div>
    {showMore && <div className="more">{more}</div>}
    {children}
  </article>
)

const ChecklistPage: React.FC<Props> = props => {
  const { callProxiedFn } = props
  // NOTE(skip): this prop is defined as optional in platform-sdk
  const [loggingIn, setLoggingIn] = useState(false)
  const askedContacts = useRef(false)
  const { value: permissionLabels } = useAsync(useCallback(
    () => callProxiedFn<Partial<Record<NativeMacPermissionAuthType, string>>>('getPermissionLabels'),
    [callProxiedFn],
  ))
  const { value: setupLabels } = useAsync(useCallback(
    () => callProxiedFn<Partial<Record<NativeMacSetupLabel, string>>>('getSetupLabels'),
    [callProxiedFn],
  ))
  const messagesAppName = setupLabels?.['messages-app'] || 'Messages'
  const fullDiskAccessLabel = permissionLabels?.['full-disk-access'] || 'Full Disk Access'
  const { authorized: contactsAuthorized } = useMacPermission(callProxiedFn, 'contacts')
  const { authorized: axAuthorized } = useMacPermission(callProxiedFn, 'accessibility')
  const { authorized: dataAuthorized, refreshAuthorization: refreshDataAuthorization } = useMacPermission(callProxiedFn, REQUIRES_FULL_DISK_ACCESS ? 'full-disk-access' : 'messages-data')
  const { authorized: automationAuthorized, refreshAuthorization: refreshAutomationAuthorization } = useMacPermission(callProxiedFn, 'automation')
  const [showMore, setShowMore] = useState(false)
  const isMessagesAppSetupFn = useCallback(async () =>
    dataAuthorized === true && callProxiedFn<boolean>('isMessagesAppSetup'), [callProxiedFn, dataAuthorized])
  const { execute: refreshMessagesAppSetup, value: isMessagesAppSetupValue, pending: isMessagesAppSetupPending } = useAsync(isMessagesAppSetupFn)
  const isMessagesAppSetup = dataAuthorized === true && !isMessagesAppSetupPending && isMessagesAppSetupValue === true

  useEffect(() => {
    window.addEventListener('focus', refreshMessagesAppSetup)
    return () => window.removeEventListener('focus', refreshMessagesAppSetup)
  }, [refreshMessagesAppSetup])

  const authorizeContacts = async () => {
    if (askedContacts.current) return openContactsPrefs()
    if (axAuthorized) setTimeout(() => callProxiedFn<void>('confirmUNCPrompt'), 1)
    await callProxiedFn('askForContactsAccess')
    askedContacts.current = true
  }

  const authorizeFullDiskAccess = () => callProxiedFn<void>('askForFullDiskAccess')

  const authorizeMessagesDir = async () => {
    await callProxiedFn<void>('askForMessagesDirAccess')
    await refreshDataAuthorization()
  }

  const isAutomationDenied = async () =>
    await callProxiedFn<NativeMacPermissionAuthStatus>('getAutomationAuthStatus') === 'denied'

  const authorizeAutomation = async () => {
    try {
      if (await isAutomationDenied()) return openAutomationPrefs()
      if (axAuthorized) callProxiedFn('confirmUNCPrompt')
      await callProxiedFn('askForAutomationAccess')
      await refreshAutomationAuthorization()
    } catch (err) {
      if (await isAutomationDenied().catch(() => false)) return openAutomationPrefs()
      console.error(err)
      texts.Sentry?.captureException(err)
      alert(`Something went wrong:\n\n${err}`)
    }
  }

  const authorizeAX = () => {
    if (SUPPORTS_PER_APP_CONTROL && !axAuthorized) return callProxiedFn<void>('askForAccessibilityAccess')
    openAXPrefs()
    if (!axAuthorized) callProxiedFn('startSysPrefsOnboarding')
  }

  // const revokeAll = () => {
  //   callProxiedFn('revokeAll')
  //   // prompt for app relaunch
  // }

  // TODO(skip): this needs to actual variant of the app e.g. "Beeper Nightly"
  const appName = <strong>Beeper Desktop</strong>
  const checklistItems: ChecklistItemProps[] = [
    {
      icon: <svg className="icon" style={{ translate: '0 1px' /* optical alignment */ }} viewBox="0 0 16 16" height="1em" width="1em"><path d="M8 4.143A1.071 1.071 0 1 0 8 2a1.071 1.071 0 0 0 0 2.143Zm-4.668 1.47 3.24.316v2.5l-.323 4.585A.383.383 0 0 0 7 13.14l.826-4.017c.045-.18.301-.18.346 0L9 13.139a.383.383 0 0 0 .752-.125L9.43 8.43v-2.5l3.239-.316a.38.38 0 0 0-.047-.756H3.379a.38.38 0 0 0-.047.756Z" /><path d="M8 0a8 8 0 1 0 0 16A8 8 0 0 0 8 0ZM1 8a7 7 0 1 1 14 0A7 7 0 0 1 1 8Z" /></svg>,
      title: permissionLabels?.accessibility || 'Accessibility',
      completed: axAuthorized ?? false,
      action: authorizeAX,
      info: 'To connect with iMessage, Beeper briefly takes control of the Messages app when necessary.',
      subtitle: SUPPORTS_PER_APP_CONTROL ? `Beeper only needs to control ${messagesAppName}.` : 'Also used to guide setup automatically.',
      more: SUPPORTS_PER_APP_CONTROL
        ? <div onClick={authorizeAX}>Try clicking the + button to add {appName}, then choosing {messagesAppName} and setting it to {setupLabels?.['always-allow'] || 'Always'} &rarr;</div>
        : <div onClick={openAXPrefs}>Try adding {appName} manually by clicking the + button and selecting it from your Applications folder &rarr;</div>,
      showMore,
    },
    {
      icon: <svg className="icon" viewBox="0 0 496 512" height="1em" width="1em"><path d="M248 104c-53 0-96 43-96 96s43 96 96 96 96-43 96-96-43-96-96-96zm0 144c-26.5 0-48-21.5-48-48s21.5-48 48-48 48 21.5 48 48-21.5 48-48 48zm0-240C111 8 0 119 0 256s111 248 248 248 248-111 248-248S385 8 248 8zm0 448c-49.7 0-95.1-18.3-130.1-48.4 14.9-23 40.4-38.6 69.6-39.5 20.8 6.4 40.6 9.6 60.5 9.6s39.7-3.1 60.5-9.6c29.2 1 54.7 16.5 69.6 39.5-35 30.1-80.4 48.4-130.1 48.4zm162.7-84.1c-24.4-31.4-62.1-51.9-105.1-51.9-10.2 0-26 9.6-57.6 9.6-31.5 0-47.4-9.6-57.6-9.6-42.9 0-80.6 20.5-105.1 51.9C61.9 339.2 48 299.2 48 256c0-110.3 89.7-200 200-200s200 89.7 200 200c0 43.2-13.9 83.2-37.3 115.9z" /></svg>,
      title: permissionLabels?.contacts || 'Contacts',
      completed: contactsAuthorized ?? false,
      action: authorizeContacts,
      info: 'Beeper can display names instead of phone numbers and email addresses.',
      more: <div onClick={openContactsPrefs}>Try opening {sysPrefsAppName} and manually checking {appName} in the list &rarr;</div>,
      showMore,
    },
    {
      icon: <svg className="icon" viewBox="0 0 16 16" height="1em" width="1em"><path d="M4 7V5a4 4 0 0 1 8 0v2h1a1 1 0 0 1 1 1v7H2V8a1 1 0 0 1 1-1h1Zm2 0h4V5a2 2 0 1 0-4 0v2Z" /></svg>,
      title: REQUIRES_FULL_DISK_ACCESS ? fullDiskAccessLabel : 'Messages Data',
      completed: dataAuthorized ?? false,
      action: REQUIRES_FULL_DISK_ACCESS ? authorizeFullDiskAccess : authorizeMessagesDir,
      info: REQUIRES_FULL_DISK_ACCESS
        ? 'Beeper needs Full Disk Access to read Messages data and attachments.'
        : 'To connect with iMessage, Beeper needs to be able to read your messages.',
      more: SUPPORTS_PER_APP_CONTROL
        ? <div onClick={authorizeFullDiskAccess}>Try clicking the + button to add {appName} to {fullDiskAccessLabel}, then choosing {setupLabels?.['bypass-system-protections'] || 'Bypass System Protections'} &rarr;</div>
        : <div onClick={authorizeFullDiskAccess}>Try granting Full Disk Access to {appName} in {sysPrefsAppName} &rarr;</div>,
      showMore,
    },
    {
      icon: <svg className="icon" viewBox="0 0 16 16" height="1em" width="1em"><path d="M9.405 1.05c-.413-1.4-2.397-1.4-2.81 0l-.1.34a1.464 1.464 0 0 1-2.105.872l-.31-.17c-1.283-.698-2.686.705-1.987 1.987l.169.311c.446.82.023 1.841-.872 2.105l-.34.1c-1.4.413-1.4 2.397 0 2.81l.34.1a1.464 1.464 0 0 1 .872 2.105l-.17.31c-.698 1.283.705 2.686 1.987 1.987l.311-.169a1.464 1.464 0 0 1 2.105.872l.1.34c.413 1.4 2.397 1.4 2.81 0l.1-.34a1.464 1.464 0 0 1 2.105-.872l.31.17c1.283.698 2.686-.705 1.987-1.987l-.169-.311a1.464 1.464 0 0 1 .872-2.105l.34-.1c1.4-.413 1.4-2.397 0-2.81l-.34-.1a1.464 1.464 0 0 1-.872-2.105l.17-.31c.698-1.283-.705-2.686-1.987-1.987l-.311.169a1.464 1.464 0 0 1-2.105-.872l-.1-.34zM8 10.93a2.929 2.929 0 1 1 0-5.86 2.929 2.929 0 0 1 0 5.858z" /></svg>,
      title: permissionLabels?.automation || 'Automation',
      completed: automationAuthorized ?? false,
      action: authorizeAutomation,
      info: 'To connect with iMessage, Beeper briefly takes control of the Messages app when necessary.',
      more: <div onClick={openAutomationPrefs}>Try opening {sysPrefsAppName} and manually checking {appName} in the list &rarr;</div>,
      showMore,
    },
  ]

  const allAuthorized = isMessagesAppSetup && checklistItems.every(i => i.completed)
  const nextUncompletedItem = checklistItems.find(i => !i.completed)

  useEffect(() => {
    if (axAuthorized) {
      callProxiedFn('stopSysPrefsOnboarding')
    }
  }, [axAuthorized])

  useEffect(() => {
    const onKeyDown = (ev: KeyboardEvent) => {
      if (['Enter', ' ', 'ArrowRight'].includes(ev.key)) {
        ev.preventDefault()
        nextUncompletedItem?.action()
      }
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [nextUncompletedItem])

  const login = () => {
    setLoggingIn(true)
    if (!loggingIn) props.login?.()
  }

  useEffect(() => {
    if (allAuthorized) login()
  }, [allAuthorized])

  const authorizeAll = async () => {
    const uncompletedItems = checklistItems.filter(i => !i.completed)
    for (const item of uncompletedItems) {
      await item.action()
      await sleep(50)
    }
  }

  const permissionsSection = () => {
    const { Tooltip } = props
    if (!Tooltip) throw new Error('Tooltip component required for ChecklistPage')

    return (
      <div className="fake-details permissions-section">
        <div className="fake-summary">
          <h4>
            <svg fill="currentColor" viewBox="0 0 448 512" height="1em" width="1em"><path d="M400 224h-24v-72C376 68.2 307.8 0 224 0S72 68.2 72 152v72H48c-26.5 0-48 21.5-48 48v192c0 26.5 21.5 48 48 48h352c26.5 0 48-21.5 48-48V272c0-26.5-21.5-48-48-48zm-104 0H152v-72c0-39.7 32.3-72 72-72s72 32.3 72 72v72z" /></svg>
            Permissions
          </h4>
          {!showMore && <div onClick={() => setShowMore(true)} className="show-more-button">Need help?</div>}
        </div>
        <div className="imessage-auth-well">
          {REQUIRES_FULL_DISK_ACCESS && (
            <div className="restart-note">
              macOS may ask you to quit and reopen Beeper. After it reopens, you'll come back here to finish.
            </div>
          )}
          {checklistItems.map(i => (
            <>
              <ChecklistItem key={i.title} {...i} Tooltip={Tooltip}>
                {nextUncompletedItem === i && (
                  <div className="authorize">
                    <button className="primary" onClick={axAuthorized ? authorizeAll : () => nextUncompletedItem.action()}>Allow</button>
                  </div>
                )}
              </ChecklistItem>
            </>
          ))}
          {/* {showMore && <div className="show-more-button"><button onClick={revokeAll}>Revoke all permissions</button></div>} */}
        </div>
      </div>
    )
  }

  return (
    <div>
      {dataAuthorized && !isMessagesAppSetupPending && isMessagesAppSetupValue === false && <SetupMessagesSection />}
      {allAuthorized
        ? (loggingIn ? 'Adding...' : <button className="primary" onClick={login}>Add iMessage</button>)
        : permissionsSection()}
    </div>
  )
}

const AppleiMessageAuth: React.FC<AuthProps> = props => {
  const { api } = props
  const callProxiedFn = useCallback(async (fnName: string) => {
    if (!api) throw new Error(`Couldn't call proxied function "${fnName}", API is falsy`)
    const payload = await api.getAsset?.(undefined, 'proxied', fnName)
    if (typeof payload !== 'string') return undefined
    return JSON.parse(payload)
  }, [api])
  if (!IS_BIG_SUR_OR_UP) {
    return (
      <div className="auth imessage-auth styled-inputs">
        <link rel="stylesheet" href={cssPath} />
        <div className="imessage-auth-well">
          <div>{MIN_MACOS_VERSION_ERROR}. Update your Mac to continue.</div>
        </div>
      </div>
    )
  }
  return (
    <div className="auth imessage-auth styled-inputs">
      <link rel="stylesheet" href={cssPath} />
      <ChecklistPage {...{ ...props, callProxiedFn }} />
    </div>
  )
}

export default AppleiMessageAuth
