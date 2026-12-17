import { promises as fs } from 'fs'
import os from 'os'
import path from 'path'
import { setTimeout as sleep } from 'timers/promises'
import { PlatformAPI, ServerEventType, OnServerEventCallback, Paginated, Thread, LoginResult, Message, CurrentUser, MessageContent, PaginationArg, ActivityType, User, texts, ServerEvent, MessageSendOptions, PhoneNumber, GetAssetOptions, SerializedSession, ThreadFolderName, SearchMessageOptions, ThreadID, MessageID, ClientContext, PaginatedWithCursors, ThreadReminder, Awaitable, ReAuthError } from '@textshq/platform-sdk'

import { BeeperAttachment, BeeperThread, TranscriptionResult } from './desktop-types'
import { APP_BUNDLE_ID } from './constants'
import { IS_BIG_SUR_OR_UP, MIN_MACOS_VERSION_ERROR, REQUIRES_FULL_DISK_ACCESS } from './common-constants'
import { csrStatus } from './csr'
import { shellExec } from './util'
import imessage, { type NativeMacPermissionAuthType, type NativePlatformAPI } from './IMessage/lib'
import { makeJSONPersistence, Persistence } from './persistence'
import { appleDateToMillisSinceEpoch, makeAppleDate } from './time'
import { parseSwiftMessageAPIJSON, reviveSwiftMessageAPIValue } from './swift-json'

imessage.isLoggingEnabled = texts.isLoggingEnabled

const SENT_ROW_COMMIT_GRACE_MS = 50

const SEND_FINISH_TIMEOUT_MS = 2 * 60 * 1_000

const SEND_FINISH_POLL_MS = 100

const isSendPending = (message: Message) =>
  message.isSender === true && (message as Message & { sendStatus?: { status?: string } | null }).sendStatus?.status === 'PENDING'

const ensureFullDiskAccess = (caller: 'getCurrentUser' | 'login') => {
  if (!REQUIRES_FULL_DISK_ACCESS) return
  const status = imessage.MacPermissions.getAuthStatus('full-disk-access')
  if (status !== 'authorized') {
    texts.log(`imsg: Full Disk Access is ${status} in ${caller}, asking to reconnect (system uptime ${Math.round(os.uptime())}s)`)
    throw new ReAuthError('Full Disk Access is required for iMessage. Reconnect and enable Beeper in System Settings > Privacy & Security > Full Disk Access.')
  }
}

const isArchived = (thread: BeeperThread) => {
  const archivedUpToOrder = thread.extra?.isArchivedUpToOrder
  if (thread.isPinned || !archivedUpToOrder) return false
  const unreadCountingOrders = thread.messages.items
    .filter(message => message.extra?.countsAsUnread === true && message.sortKey !== 0)
    .map(message => Number(message.sortKey))
  const latestOrder = Math.max(thread.extra?.lastNotifiableMessageHsOrder ?? 0, ...unreadCountingOrders)
  return archivedUpToOrder >= (latestOrder || Number.MIN_SAFE_INTEGER)
}

export default class AppleiMessage implements PlatformAPI {
  constructor(public readonly accountID: string) {}

  private persistence?: Persistence

  private swiftPlatformAPI?: NativePlatformAPI

  private onEvent: OnServerEventCallback | undefined

  private pendingThreadWrites = new Map<ThreadID, Set<Promise<unknown>>>()

  private pendingSends = new WeakSet<Promise<unknown>>()

  private archiveRequests = new Map<ThreadID, number>()

  private lifetime?: object

  private archivesAfterSendsResumed?: Promise<void>

  private eventWatchingStarted = false

  private eventWatchingStartInFlight?: Promise<void>

  private applyPersistedThreadState(thread: Thread): Thread {
    const archive = this.persistence?.getThreadProp(thread.id, 'archive')
    const reminder = this.persistence?.getThreadProp(thread.id, 'reminder')
    const extra: NonNullable<BeeperThread['extra']> = { ...(thread.extra ?? {}) }
    const archivedAtOrder = archive?.archivedAt ? appleDateToMillisSinceEpoch(archive.archivedAt) : undefined
    const isArchivedUpToOrder = archivedAtOrder != null && archive?.unsentMessageIDs?.length ? Number.MAX_SAFE_INTEGER : archivedAtOrder
    if (isArchivedUpToOrder != null) {
      extra.isArchivedUpToOrder = isArchivedUpToOrder
    } else {
      delete extra.isArchivedUpToOrder
    }

    return {
      ...thread,
      messages: thread.messages && { ...thread.messages, items: this.applyPersistedTranscriptions(thread.id, thread.messages.items) },
      extra,
      reminder,
      isPinned: this.persistence?.getThreadProp(thread.id, 'pin') === true,
      isLowPriority: this.persistence?.getThreadProp(thread.id, 'lowPriority') === true,
    }
  }

  private applyPersistedTranscription<M extends Message>(threadID: ThreadID, message: M): M {
    const [attachment, ...otherAttachments] = message.attachments ?? []
    if (!attachment) return message
    const transcription = this.persistence?.getTranscription(threadID, message.id)
    if (!transcription) return message
    const transcribedAttachment: BeeperAttachment = { ...attachment, transcription }
    return { ...message, attachments: [transcribedAttachment, ...otherAttachments] }
  }

  private applyPersistedTranscriptions<M extends Message>(threadID: ThreadID, messages: M[]): M[] {
    return messages.map(message => this.applyPersistedTranscription(threadID, message))
  }

  private applyPersistedTranscriptionsToEvent(event: ServerEvent): ServerEvent {
    if (event.type !== ServerEventType.STATE_SYNC || event.objectName !== 'message') return event
    if (event.mutationType !== 'upsert' && event.mutationType !== 'update') return event
    const { threadID } = event.objectIDs
    if (!threadID) return event
    return {
      ...event,
      entries: event.entries.map(entry => (typeof entry === 'object' && 'attachments' in entry ? this.applyPersistedTranscription(threadID, entry as Message) : entry)),
    } as ServerEvent
  }

  // eslint-disable-next-line class-methods-use-this
  private async ensureDB() {
    try {
      await imessage.MacPermissions.validateDatabaseAccess()
    } catch (error: unknown) {
      texts.error("imsg: couldn't validate Messages database access:", error)
      throw new ReAuthError('Couldn’t access your Messages data. Open Messages.app and finish setup, then restart Beeper if needed.', { cause: error })
    }
    // at this point, we can definitely read the imsg database
    texts.log('imsg: validated Messages database access')
  }

  getCurrentUser = async (): Promise<CurrentUser> => {
    // Desktop calls this while restoring saved accounts, before loading threads.
    ensureFullDiskAccess('getCurrentUser')
    const swiftAPI = this.swiftPlatformAPI!
    return parseSwiftMessageAPIJSON<CurrentUser>(await swiftAPI.getCurrentUser())
  }

  login = async (): Promise<LoginResult> => {
    try {
      ensureFullDiskAccess('login')
      await this.ensureDB()
      return { type: 'success' }
    } catch (error) {
      const errorMessage = error instanceof Error ? error.message : 'Couldn’t connect to iMessage. Please try again.'
      return { type: 'error', errorMessage }
    }
  }

  private sipEnabled = csrStatus().then(status => {
    const enabled = status.includes('enabled.')
    texts.trackPlatformEvent({
      platform: 'imessage',
      csrutilStatus: status,
      enabled,
    })
    return enabled
  }).catch(console.error)

  private experiments = ''

  init = async (session: SerializedSession, { dataDirPath }: ClientContext) => {
    // Initialization must work without FDA so onboarding and reauthorization can request it.
    if (session && !IS_BIG_SUR_OR_UP) throw new Error(MIN_MACOS_VERSION_ERROR)
    const userDataDirPath = path.dirname(dataDirPath)
    this.experiments = await fs.readFile(path.join(userDataDirPath, 'imessage-enabled-experiments'), 'utf-8').catch(() => '')
    imessage.enabledExperiments = this.experiments
    texts.log('imessage enabledExperiments', imessage.enabledExperiments)
    texts.log('imessage useSecondaryMessagesInstance', imessage.useSecondaryMessagesInstance)
    if (texts.IS_DEV) texts.log(`imsg: session: ${JSON.stringify(session, undefined, 2)}`)
    this.persistence = await makeJSONPersistence(path.join(userDataDirPath, 'platform-imessage.json'))
    this.swiftPlatformAPI ??= new imessage.PlatformAPI(this.accountID)
    this.archivesAfterSendsResumed = undefined
    this.lifetime = {}
  }

  // eslint-disable-next-line class-methods-use-this
  serializeSession = () => ({})

  dispose = async () => {
    this.lifetime = undefined
    await this.swiftPlatformAPI?.dispose()
  }

  subscribeToEvents = async (onEvent: OnServerEventCallback): Promise<void> => {
    this.onEvent = (events: ServerEvent[]) => {
      const evs: ServerEvent[] = []
      events.forEach(event => {
        if (event.type === ServerEventType.TOAST) {
          texts.Sentry.captureMessage(`iMessage: ${event.toast.text}`)
        } else {
          if (event.type === ServerEventType.STATE_SYNC && event.objectName === 'thread' && event.mutationType === 'delete') {
            event.entries.forEach(threadID => this.persistence?.deleteThread(threadID))
          }
          evs.push(this.applyPersistedTranscriptionsToEvent(reviveSwiftMessageAPIValue(event)))
        }
      })
      onEvent(evs)
    }
    await this.swiftPlatformAPI!.subscribeToEvents(this.onEvent)
  }

  startEventWatchingFromCurrentState = async (): Promise<void> => {
    if (this.eventWatchingStarted) return
    if (this.eventWatchingStartInFlight) return this.eventWatchingStartInFlight
    this.eventWatchingStartInFlight = this.swiftPlatformAPI!.startEventWatchingFromCurrentState()
      .then(() => {
        this.eventWatchingStarted = true
      })
      .finally(() => {
        this.eventWatchingStartInFlight = undefined
      })
    return this.eventWatchingStartInFlight
  }

  private startEventWatchingAfterInitialThreads = async (): Promise<void> => {
    if (!this.onEvent || this.eventWatchingStarted) return
    await this.startEventWatchingFromCurrentState().catch(error => {
      texts.error('imsg: event watching startup failed:', error)
    })
    await this.deletePersistedPropsOfDeletedThreads().catch(error => {
      texts.error('imsg: pruning persisted thread props failed:', error)
    })
  }

  private deletePersistedPropsOfDeletedThreads = async (): Promise<void> => {
    if (!this.persistence) return
    const threadIDs = new Set(parseSwiftMessageAPIJSON<ThreadID[]>(await this.swiftPlatformAPI!.getThreadIDs()))
    for (const threadID of this.persistence.threadIDs()) {
      if (!threadIDs.has(threadID)) this.persistence.deleteThread(threadID)
    }
  }

  pinThread = async (hashedThreadID: ThreadID, pinned: boolean) => {
    this.persistence?.setThreadProp(hashedThreadID, 'pin', pinned)
    this.onEvent?.([{
      type: ServerEventType.STATE_SYNC,
      objectName: 'thread',
      mutationType: 'update',
      entries: [{ id: hashedThreadID, isPinned: pinned }],
      objectIDs: {},
    }])
  }

  getThread = async (hashedThreadID: ThreadID) => {
    const swiftAPI = this.swiftPlatformAPI!
    const parsed = parseSwiftMessageAPIJSON<Thread | null>(await swiftAPI.getThread(hashedThreadID))
    return parsed ? this.applyPersistedThreadState(parsed) : undefined
  }

  createThread = async (userIDs: string[], title?: string, message?: string) => {
    const swiftAPI = this.swiftPlatformAPI!
    const result = parseSwiftMessageAPIJSON<Thread | boolean>(await swiftAPI.createThread(userIDs, title, message))
    return typeof result === 'object' ? this.applyPersistedThreadState(result) : result
  }

  // eslint-disable-next-line class-methods-use-this
  getUser = async (ids: { userID?: string } | { username?: string } | { phoneNumber?: PhoneNumber } | { email?: string }): Promise<User | undefined> => {
    // TODO: find if actually registered on imessage
    if ('phoneNumber' in ids) return { id: ids.phoneNumber!, phoneNumber: ids.phoneNumber }
    if ('email' in ids) return { id: ids.email!, email: ids.email }
  }

  private getThreadsPage = async (folderName: ThreadFolderName, pagination?: PaginationArg) => {
    const response = parseSwiftMessageAPIJSON<PaginatedWithCursors<Thread>>(await this.swiftPlatformAPI!.getThreads(
      folderName,
      pagination,
    ))
    return {
      ...response,
      items: response.items.map(thread => this.applyPersistedThreadState(thread)),
    }
  }

  getThreads = async (folderName: ThreadFolderName, pagination?: PaginationArg, excludeArchived?: boolean): Promise<PaginatedWithCursors<Thread>> => {
    texts.log(`imsg/getThreads: requested folder ${folderName}, pagination: ${JSON.stringify(pagination)}`)
    if (texts.isLoggingEnabled) console.time('imsg getThreads')
    let page = await this.getThreadsPage(folderName, pagination)
    this.archivesAfterSendsResumed ??= this.resumeArchivesAfterSends().catch(error => {
      texts.error('imsg: resuming archives that waited for unsent messages failed:', error)
      this.archivesAfterSendsResumed = undefined
    })
    if (folderName === 'normal' && !pagination?.cursor) {
      await this.startEventWatchingAfterInitialThreads()
    }
    const listed = (threads: Thread[]) => (excludeArchived ? threads.filter(thread => !isArchived(thread as BeeperThread)) : threads)
    const items = listed(page.items)
    const pageSize = page.items.length
    while (excludeArchived && pagination?.direction !== 'after' && items.length < pageSize && page.hasMore && page.oldestCursor) {
      page = await this.getThreadsPage(folderName, { cursor: page.oldestCursor, direction: 'before' })
      items.push(...listed(page.items))
    }
    if (texts.isLoggingEnabled) console.timeEnd('imsg getThreads')
    return { ...page, items }
  }

  getMessages = async (hashedThreadID: ThreadID, pagination?: PaginationArg): Promise<Paginated<Message>> => {
    const swiftAPI = this.swiftPlatformAPI!
    const response = parseSwiftMessageAPIJSON<Paginated<Message>>(await swiftAPI.getMessages(
      hashedThreadID,
      pagination,
    ))
    return { ...response, items: this.applyPersistedTranscriptions(hashedThreadID, response.items) }
  }

  getMessage = async (hashedThreadID: ThreadID, messageID: MessageID) => {
    const swiftAPI = this.swiftPlatformAPI!
    const parsed = parseSwiftMessageAPIJSON<Message | null>(await swiftAPI.getMessage(
      hashedThreadID,
      messageID,
    ))
    return parsed ? this.applyPersistedTranscription(hashedThreadID, parsed) : undefined
  }

  getOriginalObject = async (objName: 'thread' | 'message', objectID: ThreadID | MessageID): Promise<string> =>
    this.swiftPlatformAPI!.getOriginalObject(objName, objectID)

  searchMessages = async (typed: string, pagination?: PaginationArg, options?: SearchMessageOptions): Promise<PaginatedWithCursors<Message>> => {
    const swiftAPI = this.swiftPlatformAPI!
    const response = parseSwiftMessageAPIJSON<PaginatedWithCursors<Message>>(await swiftAPI.searchMessages(
      typed,
      options?.threadID,
      Boolean(options?.mediaType),
      options?.sender,
      pagination,
      undefined,
    ))
    return {
      ...response,
      items: response.items.map(message => (message.threadID ? this.applyPersistedTranscription(message.threadID, message) : message)),
    }
  }

  private sendFileFromFilePath = async (threadID: ThreadID, filePath: string, quotedMessageID?: MessageID): Promise<boolean | Message[]> =>
    parseSwiftMessageAPIJSON<boolean | Message[]>(await this.swiftPlatformAPI!.sendMessage(threadID, undefined, filePath, quotedMessageID))

  private sendFileFromBuffer = async (threadID: ThreadID, fileBuffer: Buffer, fileName?: string, quotedMessageID?: string): Promise<boolean | Message[]> =>
    parseSwiftMessageAPIJSON<boolean | Message[]>(await this.swiftPlatformAPI!.sendFileFromBuffer(threadID, fileBuffer, fileName, quotedMessageID))

  private sendingMessagesCount = 0

  private trackPendingWrite<T>(hashedThreadID: ThreadID, write: Promise<T>): Promise<T> {
    const writes = this.pendingThreadWrites.get(hashedThreadID) ?? new Set<Promise<unknown>>()
    this.pendingThreadWrites.set(hashedThreadID, writes)
    writes.add(write)
    const settle = () => {
      writes.delete(write)
      if (writes.size === 0 && this.pendingThreadWrites.get(hashedThreadID) === writes) this.pendingThreadWrites.delete(hashedThreadID)
    }
    write.then(settle, settle)
    return write
  }

  sendMessage = (hashedThreadID: ThreadID, content: MessageContent, options: MessageSendOptions = {}): Promise<boolean | Message[]> => {
    const send = this.trackPendingWrite(hashedThreadID, this.sendMessageNow(hashedThreadID, content, options))
    this.pendingSends.add(send)
    return send
  }

  private sendMessageNow = async (hashedThreadID: ThreadID, content: MessageContent, options: MessageSendOptions = {}): Promise<boolean | Message[]> => {
    // if (IS_TAHOE_OR_UP && options.quotedMessageID) throw Error('replies are not supported on macOS Tahoe')
    try {
      this.sendingMessagesCount++
      const { quotedMessageID } = options
      if (content.fileBuffer) {
        return await this.sendFileFromBuffer(hashedThreadID, content.fileBuffer, content.fileName, quotedMessageID)
      }
      if (content.filePath) {
        return await this.sendFileFromFilePath(hashedThreadID, content.filePath, quotedMessageID)
      }
      return parseSwiftMessageAPIJSON<boolean | Message[]>(await this.swiftPlatformAPI!.sendMessage(hashedThreadID, content.text, undefined, quotedMessageID))
    } finally {
      this.sendingMessagesCount--
    }
  }

  editMessage = async (hashedThreadID: ThreadID, messageID: MessageID, content: MessageContent) => {
    await this.swiftPlatformAPI!.editMessage(hashedThreadID, messageID, content.text)
    return true
  }

  updateThread = async (hashedThreadID: ThreadID, updates: Partial<Thread>) => {
    if ('mutedUntil' in updates) {
      await this.swiftPlatformAPI!.updateThread(hashedThreadID, updates.mutedUntil === 'forever')
    }
    if ('isLowPriority' in updates) {
      if (updates.isLowPriority) {
        this.persistence?.setThreadProp(hashedThreadID, 'lowPriority', true)
      } else {
        this.persistence?.deleteThreadProp(hashedThreadID, 'lowPriority')
      }
    }
  }

  deleteThread = async (hashedThreadID: ThreadID) => {
    await this.swiftPlatformAPI!.deleteThread(hashedThreadID)
    this.persistence?.deleteThread(hashedThreadID)
  }

  sendActivityIndicator = async (type: ActivityType, hashedThreadID?: ThreadID) => {
    if (this.sendingMessagesCount > 0) return
    return this.swiftPlatformAPI!.sendActivityIndicator(type, hashedThreadID)
  }

  addReaction = async (hashedThreadID: ThreadID, messageID: MessageID, reactionKey: string) =>
    this.trackPendingWrite(hashedThreadID, this.swiftPlatformAPI!.addReaction(hashedThreadID, messageID, reactionKey))

  removeReaction = async (hashedThreadID: ThreadID, messageID: MessageID, reactionKey: string) =>
    this.trackPendingWrite(hashedThreadID, this.swiftPlatformAPI!.removeReaction(hashedThreadID, messageID, reactionKey))

  loadAttachment = async (messageID: MessageID) =>
    this.swiftPlatformAPI!.loadAttachment(messageID)

  deleteMessage = async (hashedThreadID: ThreadID, messageID: MessageID) => {
    const swiftAPI = this.swiftPlatformAPI!
    await swiftAPI.deleteMessage(hashedThreadID, messageID)
    this.persistence?.deleteTranscription(hashedThreadID, messageID)
  }

  markAsUnread = (hashedThreadID: ThreadID) => this.swiftPlatformAPI!.markAsUnread(hashedThreadID)

  sendReadReceipt = (hashedThreadID: ThreadID) =>
    this.swiftPlatformAPI!.sendReadReceipt(hashedThreadID)

  notifyAnyway = (hashedThreadID: ThreadID) => this.swiftPlatformAPI!.notifyAnyway(hashedThreadID)

  onThreadSelected = async (hashedThreadID: ThreadID | null) => {
    if (!this.onEvent) return

    const swiftAPI = this.swiftPlatformAPI!
    return swiftAPI.onThreadSelected(hashedThreadID, this.onEvent)
  }

  private proxiedAuthFns = {
    isMessagesAppSetup: () => imessage.MacPermissions.validateDatabaseAccess().then(() => true, () => false),
    canAccessMessagesDir: () => imessage.MacPermissions.canAccessMessagesDir().then(() => true, () => false),
    askForAutomationAccess: () => imessage.MacPermissions.askForAutomationAccess().then(() => true),
    askForMessagesDirAccess: () => imessage.MacPermissions.askForMessagesDirAccess(),
    // Used by Beeper Desktop (AccountStore).
    getAccessibilityPermissionLabel: () => imessage.MacPermissions.getPermissionLabel('accessibility'),
    /** Titles as System Settings > Privacy & Security shows them, in its language. */
    getPermissionLabels: async (): Promise<Record<NativeMacPermissionAuthType, string>> => {
      const types = ['accessibility', 'contacts', 'full-disk-access', 'automation'] as const
      const labels = await Promise.all(types.map(type => imessage.MacPermissions.getPermissionLabel(type)))
      return Object.fromEntries(types.map((type, i) => [type, labels[i]])) as Record<NativeMacPermissionAuthType, string>
    },
    getAccessibilityAuthStatus: () => imessage.MacPermissions.getAuthStatus('accessibility'),
    getContactsAuthStatus: () => imessage.MacPermissions.getAuthStatus('contacts'),
    getFullDiskAccessAuthStatus: () => imessage.MacPermissions.getAuthStatus('full-disk-access'),
    getAutomationAuthStatus: () => imessage.MacPermissions.getAuthStatus('automation'),
    askForContactsAccess: () => imessage.MacPermissions.askForContactsAccess(),
    askForFullDiskAccess: () => imessage.MacPermissions.askForFullDiskAccess(),
    confirmUNCPrompt: () => imessage.confirmUNCPrompt(),
    disableMessagesNotifications: () => imessage.disableMessagesNotifications(),
    startSysPrefsOnboarding: () => imessage.SystemSettingsOnboarding.start(),
    stopSysPrefsOnboarding: () => imessage.SystemSettingsOnboarding.stop(),
    isSIPEnabled: () => this.sipEnabled,
    revokeFDA: async () => {
      await shellExec('/usr/bin/tccutil', 'reset', 'SystemPolicyAllFiles', APP_BUNDLE_ID)
      return true
    },
    revokeAll: async () => {
      await shellExec('/usr/bin/tccutil', 'reset', 'All', 'com.googlecode.iterm2')
      return true
    },
    isNotificationsEnabledForMessages: () => imessage.isNotificationsEnabledForMessages,
    revealSettings: () => imessage.revealSettings?.(),
  } satisfies Record<string, () => Awaitable<boolean | string | void | Record<string, string>>>

  getAsset = async (_fetchOptions?: GetAssetOptions, ...[pathHex, methodName]: string[]) => {
    if (pathHex === 'proxied') {
      const methodNameIsValid = (name: string): name is keyof typeof this.proxiedAuthFns =>
        Object.keys(this.proxiedAuthFns).includes(name)
      if (!methodNameIsValid(methodName)) throw new Error(`Unknown proxied method name "${methodName}"`)

      const result = await this.proxiedAuthFns[methodName]()
      const json = JSON.stringify(result)
      return json === undefined ? 'null' : json
    }

    return this.swiftPlatformAPI!.getAsset(pathHex, methodName)
  }

  setTranscription = async (hashedThreadID: ThreadID, messageID: MessageID, transcription: TranscriptionResult) => {
    const { transcription: text, engine, language } = transcription
    this.persistence?.setTranscription(hashedThreadID, messageID, { transcription: text, engine, language })
  }

  setThreadReminder = async (threadID: string, reminder: ThreadReminder) => {
    // `threadID` should be hashed already.
    this.persistence?.setThreadProp(threadID, 'reminder', reminder)
  }

  clearThreadReminder = async (threadID: string) => {
    // `threadID` should be hashed already.
    this.persistence?.deleteThreadProp(threadID, 'reminder')
  }

  recordThreadReminderElapsed = async (threadID: string) => {
    // `threadID` should be hashed already.
    // NOTE: This function effectively replicates the behavior of `BeeperClient#recordThreadReminderElapsed`.
    const reminder = this.persistence?.getThreadProp(threadID, 'reminder')

    // https://github.com/beeper/beeper-desktop-new/blob/8a605b41935215c0380063f71e30048c0efeb588/src/pas-server/beeper/BeeperClient.ts#L893
    if (!reminder || !reminder.remindAtMs) {
      texts.error(`imsg: can't record nonexistent reminder for ${threadID} as being elapsed`)
      return
    }

    // Update the thread's timestamp in the renderer.
    // https://github.com/beeper/beeper-desktop-new/blob/8a605b41935215c0380063f71e30048c0efeb588/src/pas-server/beeper/BeeperClient.ts#L898
    this.onEvent?.([{
      type: ServerEventType.STATE_SYNC,
      objectName: 'thread',
      mutationType: 'update',
      entries: [{ id: threadID, timestamp: new Date(reminder.remindAtMs) }],
      objectIDs: {},
    }])

    this.persistence?.setThreadProp(threadID, 'reminder', {
      ...reminder,
      userRemindedAt: Date.now(),
    })
  }

  private syncArchive(hashedThreadID: ThreadID, archivedUpTo: Date | undefined, unsentMessageIDs: MessageID[] = []) {
    const newArchivalOrder = unsentMessageIDs.length ? Number.MAX_SAFE_INTEGER : archivedUpTo?.getTime()
    if (archivedUpTo) {
      const persistedArchivedAt = makeAppleDate(archivedUpTo)
      texts.log(`imsg/archive/${hashedThreadID}: setting isArchivedUpToOrder=${newArchivalOrder} ("${persistedArchivedAt}", ${unsentMessageIDs.length} unsent)`)
      this.persistence?.setThreadProp(hashedThreadID, 'archive', unsentMessageIDs.length
        ? { archivedAt: persistedArchivedAt, unsentMessageIDs }
        : { archivedAt: persistedArchivedAt })
    } else {
      texts.log(`imsg/archive/${hashedThreadID}: unarchiving`)
      this.persistence?.deleteThreadProp(hashedThreadID, 'archive')
    }
    const patch: Partial<BeeperThread> = {
      extra: {
        isArchivedUpToOrder: archivedUpTo ? newArchivalOrder : null,
        isArchivedUpto: null,
      },
    }
    texts.log(`imsg/archive/${hashedThreadID}: syncing thread ${hashedThreadID} with patch: ${JSON.stringify(patch)}`)
    this.onEvent?.([{
      type: ServerEventType.STATE_SYNC,
      objectName: 'thread',
      mutationType: 'update',
      entries: [{ id: hashedThreadID, ...patch }],
      objectIDs: {},
    }])
  }

  private async resolveArchive(hashedThreadID: ThreadID, archivedAt: Date, unsentMessageIDs: MessageID[]) {
    const messages = await Promise.all(unsentMessageIDs.map(messageID => this.getMessage(hashedThreadID, messageID)))
    if (messages.some(message => message?.isErrored)) {
      texts.log(`imsg/archive/${hashedThreadID}: a message sent before archiving failed, keeping the chat in the inbox`)
      return undefined
    }
    const latestMessages = await this.getMessages(hashedThreadID)
    if (latestMessages.items.some(message => !message.isSender && Number(message.sortKey) > archivedAt.getTime())) return archivedAt
    if (messages.some(message => message && isSendPending(message))) return 'pending' as const
    return new Date(Math.max(archivedAt.getTime(), ...messages.map(message => Number(message?.sortKey) || 0)))
  }

  private async archiveAfterSends(hashedThreadID: ThreadID, archivedAt: Date, unsentMessageIDs: MessageID[], isCurrent: () => boolean) {
    texts.log(`imsg/archive/${hashedThreadID}: waiting for ${unsentMessageIDs.length} unsent message(s) to go out`)
    const deadline = Date.now() + SEND_FINISH_TIMEOUT_MS
    let archivedUpTo: Date | 'pending' | undefined = 'pending'
    for (;;) {
      try {
        archivedUpTo = await this.resolveArchive(hashedThreadID, archivedAt, unsentMessageIDs)
      } catch (error) {
        texts.error(`imsg/archive/${hashedThreadID}: checking unsent messages failed, retrying:`, error)
      }
      if (!isCurrent()) return
      if (archivedUpTo !== 'pending') break
      if (Date.now() >= deadline) {
        texts.log(`imsg/archive/${hashedThreadID}: messages still unsent after ${SEND_FINISH_TIMEOUT_MS} ms, archiving anyway`)
        archivedUpTo = archivedAt
        break
      }
      await sleep(SEND_FINISH_POLL_MS)
      if (!isCurrent()) return
    }
    this.syncArchive(hashedThreadID, archivedUpTo)
  }

  private watchArchiveAfterSends(hashedThreadID: ThreadID, archivedAt: Date, unsentMessageIDs: MessageID[], isCurrent: () => boolean) {
    this.archiveAfterSends(hashedThreadID, archivedAt, unsentMessageIDs, isCurrent).catch(error => {
      texts.error(`imsg/archive/${hashedThreadID}: waiting for unsent messages failed:`, error)
    })
  }

  private nextArchiveRequest(hashedThreadID: ThreadID) {
    const archiveRequest = (this.archiveRequests.get(hashedThreadID) ?? 0) + 1
    this.archiveRequests.set(hashedThreadID, archiveRequest)
    const { lifetime } = this
    return () => lifetime !== undefined && this.lifetime === lifetime && this.archiveRequests.get(hashedThreadID) === archiveRequest
  }

  private resumeArchivesAfterSends = async () => {
    for (const hashedThreadID of this.persistence?.threadIDs() ?? []) {
      const archive = this.persistence?.getThreadProp(hashedThreadID, 'archive')
      const archivedAtMs = archive?.archivedAt && appleDateToMillisSinceEpoch(archive.archivedAt)
      if (!archive?.unsentMessageIDs?.length || !archivedAtMs) continue
      const archivedAt = new Date(archivedAtMs)
      const isCurrent = this.nextArchiveRequest(hashedThreadID)
      try {
        const archivedUpTo = await this.resolveArchive(hashedThreadID, archivedAt, archive.unsentMessageIDs)
        if (!isCurrent()) continue
        if (archivedUpTo === 'pending') {
          this.watchArchiveAfterSends(hashedThreadID, archivedAt, archive.unsentMessageIDs, isCurrent)
        } else {
          this.syncArchive(hashedThreadID, archivedUpTo)
        }
      } catch (error) {
        texts.error(`imsg/archive/${hashedThreadID}: resuming the archive failed, dropping its unsent messages:`, error)
        if (isCurrent()) this.syncArchive(hashedThreadID, archivedAt)
      }
    }
  }

  archiveThread = async (hashedThreadID: string, archived: boolean) => {
    const isCurrent = this.nextArchiveRequest(hashedThreadID)

    if (archived) {
      const pendingWrites = this.pendingThreadWrites.get(hashedThreadID)
      if (pendingWrites?.size) {
        texts.log(`imsg/archive/${hashedThreadID}: waiting for ${pendingWrites.size} pending send(s) or reaction(s)`)
        const writes = [...pendingWrites]
        const results = await Promise.allSettled(writes)
        await sleep(SENT_ROW_COMMIT_GRACE_MS)
        if (results.some((result, index) => result.status === 'rejected' && this.pendingSends.has(writes[index]))) {
          texts.log(`imsg/archive/${hashedThreadID}: a send made before archiving failed, keeping the chat in the inbox`)
          if (isCurrent()) this.syncArchive(hashedThreadID, undefined)
          return
        }
      }

      let now: Date
      let unsentMessages: Message[]
      try {
        const chat = await this.getThread(hashedThreadID)
        if (!chat) {
          texts.log(`imsg/archive/${hashedThreadID}: chat not found in iMessage, deleting from Beeper`)
          this.onEvent?.([{
            type: ServerEventType.STATE_SYNC,
            objectName: 'thread',
            mutationType: 'delete',
            entries: [hashedThreadID],
            objectIDs: {},
          }])
          return
        }

        // Archive cutoff is `now`, not the DB's latest-message date: the renderer
        // un-archives when its cached latest-message sortKey exceeds
        // `isArchivedUpToOrder`, and its cache can outrun the DB when a message
        // was deleted for all devices (gone from `chat_message_join`) — we don't
        // observe those deletions, so `now` is the only value guaranteed to cover
        // anything still cached.
        now = new Date()
        unsentMessages = (await this.getMessages(hashedThreadID)).items.filter(isSendPending)
      } catch (error) {
        texts.error(`imsg/archive/${hashedThreadID}: checking the chat before archiving failed, archiving now:`, error)
        if (isCurrent()) this.syncArchive(hashedThreadID, new Date())
        return
      }
      if (!isCurrent()) {
        texts.log(`imsg/archive/${hashedThreadID}: a newer archive or unarchive came in while this one waited, skipping`)
        return
      }
      if (!unsentMessages.length) {
        this.syncArchive(hashedThreadID, now)
        return
      }
      const unsentMessageIDs = unsentMessages.map(message => message.id)
      this.syncArchive(hashedThreadID, now, unsentMessageIDs)
      this.watchArchiveAfterSends(hashedThreadID, now, unsentMessageIDs, isCurrent)
    } else {
      this.syncArchive(hashedThreadID, undefined)
    }
  }
}
