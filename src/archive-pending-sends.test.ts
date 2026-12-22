import './tests/fix-env'

import { promises as fs } from 'fs'
import { ServerEventType, texts, type Message, type ServerEvent, type Thread } from '@textshq/platform-sdk'
import AppleiMessage from './api'
import imessage, { type NativePlatformAPI } from './IMessage/lib'
import { Persistence, type PersistedData } from './persistence'
import { appleDateToMillisSinceEpoch, makeAppleDate } from './time'

let persistedData: PersistedData = {}
let activePersistence: Persistence

jest.mock('./IMessage/lib', () => ({
  __esModule: true,
  default: {
    PlatformAPI: jest.fn(),
    MacPermissions: {
      getAuthStatus: jest.fn(() => 'authorized'),
      validateDatabaseAccess: jest.fn(),
      askForFullDiskAccess: jest.fn(),
    },
  },
}))
jest.mock('./csr', () => ({ csrStatus: async () => 'enabled.' }))
jest.mock('./common-constants', () => ({
  ...jest.requireActual('./common-constants') as typeof import('./common-constants'),
  IS_BIG_SUR_OR_UP: true,
}))
jest.mock('./persistence', () => {
  const actual = jest.requireActual('./persistence') as typeof import('./persistence')
  return {
    ...actual,
    makeJSONPersistence: jest.fn(async () => {
      activePersistence = new actual.Persistence(async content => {
        persistedData = JSON.parse(content) as PersistedData
      }, structuredClone(persistedData))
      return activePersistence
    }),
  }
})

const THREAD_ID = 'imsg##thread:test-chat'
const context = { accountID: 'test-account', dataDirPath: '/test/imessage/account' }

type SwiftCallback = (events: ServerEvent[]) => void

const makeMessage = (overrides: Partial<Message> & { id: string, sortKey: number, sendStatus?: { status: string } | null }): Message => ({
  timestamp: new Date(overrides.sortKey),
  senderID: overrides.isSender === false ? 'other' : 'me',
  isSender: overrides.isSender ?? true,
  extra: { countsAsUnread: true },
  ...overrides,
} as Message)

const makeThread = (id = THREAD_ID, messages: Message[] = []): Thread => ({
  id,
  type: 'single',
  isUnread: false,
  isReadOnly: false,
  messages: { items: messages, hasMore: false },
  participants: { items: [], hasMore: false },
} as Thread)

const createHarness = async (initialData: PersistedData = {}) => {
  persistedData = structuredClone(initialData)
  let swiftCallback: SwiftCallback | undefined
  const emitted: ServerEvent[][] = []
  const nativeAPI = {
    dispose: jest.fn().mockResolvedValue(undefined),
    subscribeToEvents: jest.fn(async (cb: SwiftCallback) => {
      swiftCallback = cb
    }),
    startEventWatchingFromCurrentState: jest.fn().mockResolvedValue(undefined),
    getThreadIDs: jest.fn().mockResolvedValue(JSON.stringify([THREAD_ID])),
    getThreads: jest.fn().mockResolvedValue(JSON.stringify({ items: [makeThread()], hasMore: false, oldestCursor: '' })),
    getThread: jest.fn().mockResolvedValue(JSON.stringify(makeThread())),
    getMessages: jest.fn().mockResolvedValue(JSON.stringify({ items: [], hasMore: false })),
    getMessage: jest.fn().mockResolvedValue(JSON.stringify(null)),
    sendMessage: jest.fn().mockResolvedValue(JSON.stringify([])),
    addReaction: jest.fn().mockResolvedValue(undefined),
  }
  jest.mocked(imessage.PlatformAPI).mockImplementation(() => nativeAPI as unknown as NativePlatformAPI)

  const api = new AppleiMessage(context.accountID)
  await api.init({}, context)
  await api.subscribeToEvents(events => {
    emitted.push(events)
  })

  return {
    api,
    nativeAPI,
    emitted,
    emitFromSwift: (events: ServerEvent[]) => {
      swiftCallback?.(events)
    },
    getArchive: (threadID = THREAD_ID) => activePersistence.getThreadProp(threadID, 'archive'),
  }
}

beforeEach(() => {
  jest.clearAllMocks()
  Object.assign(texts, { log: jest.fn(), error: jest.fn(), trackPlatformEvent: jest.fn() })
  jest.spyOn(fs, 'readFile').mockResolvedValue('')
})

afterEach(() => {
  jest.restoreAllMocks()
})

test('plain archive without pending sends stores only archivedAt and emits finite cutoff', async () => {
  const { api, emitted, getArchive } = await createHarness()
  await api.archiveThread(THREAD_ID, true)

  const archive = getArchive()
  expect(archive?.archivedAt).toBeDefined()
  expect(archive?.unsentMessageIDs).toBeUndefined()
  const order = (emitted.at(-1)?.[0] as { entries: Array<{ extra: { isArchivedUpToOrder: number } }> }).entries[0].extra.isArchivedUpToOrder
  expect(order).toBe(appleDateToMillisSinceEpoch(archive!.archivedAt))
  expect(order).not.toBe(Number.MAX_SAFE_INTEGER)
})

test('pending send re-date prepends thread update ahead of message update in same batch and records raisedFromArchivedAt', async () => {
  const { api, nativeAPI, emitted, emitFromSwift, getArchive } = await createHarness()
  const t0 = Date.now() - 20
  const pendingMsg = makeMessage({ id: 'm1', sortKey: t0, sendStatus: { status: 'PENDING' } })
  nativeAPI.getMessages.mockResolvedValue(JSON.stringify({ items: [pendingMsg], hasMore: false }))
  nativeAPI.getMessage.mockResolvedValue(JSON.stringify(pendingMsg))

  await api.archiveThread(THREAD_ID, true)
  const initialArchive = getArchive()!
  const initialCutoff = appleDateToMillisSinceEpoch(initialArchive.archivedAt)!
  expect(initialArchive.unsentMessageIDs).toEqual(['m1'])
  expect(initialCutoff).not.toBe(Number.MAX_SAFE_INTEGER)

  emitted.length = 0
  const finalSortKey = initialCutoff + 500
  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'update',
    objectIDs: { threadID: THREAD_ID },
    entries: [makeMessage({ id: 'm1', sortKey: finalSortKey, sendStatus: null })],
  }])

  expect(emitted).toHaveLength(1)
  expect(emitted[0]).toHaveLength(2)
  expect(emitted[0][0]).toMatchObject({
    objectName: 'thread',
    mutationType: 'update',
    entries: [{ id: THREAD_ID, extra: { isArchivedUpToOrder: finalSortKey, isArchivedUpto: null } }],
  })
  expect(emitted[0][1]).toMatchObject({ objectName: 'message', mutationType: 'update' })
  expect(getArchive()).toEqual({
    archivedAt: makeAppleDate(new Date(finalSortKey)),
    raisedFromArchivedAt: initialArchive.archivedAt,
  })
})

test('late delivery failure (isErrored) unarchives the chat in the same batch', async () => {
  const { api, nativeAPI, emitted, emitFromSwift, getArchive } = await createHarness()
  const t0 = Date.now() - 20
  const pendingMsg = makeMessage({ id: 'm1', sortKey: t0, sendStatus: { status: 'PENDING' } })
  nativeAPI.getMessages.mockResolvedValue(JSON.stringify({ items: [pendingMsg], hasMore: false }))
  nativeAPI.getMessage.mockResolvedValue(JSON.stringify(pendingMsg))

  await api.archiveThread(THREAD_ID, true)
  emitted.length = 0

  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'update',
    objectIDs: { threadID: THREAD_ID },
    entries: [makeMessage({ id: 'm1', sortKey: t0, isErrored: true, sendStatus: null })],
  }])

  expect(getArchive()).toBeUndefined()
  expect(emitted[0][0]).toMatchObject({
    objectName: 'thread',
    mutationType: 'update',
    entries: [{ id: THREAD_ID, extra: { isArchivedUpToOrder: null, isArchivedUpto: null } }],
  })
})

test('rejected send and errored send result unarchive, while rejected reaction still archives', async () => {
  const { api, nativeAPI, emitted, getArchive } = await createHarness()

  let rejectSend!: (err: Error) => void
  nativeAPI.sendMessage.mockReturnValueOnce(new Promise<string>((_res, rej) => { rejectSend = rej }))
  const sendPromise = api.sendMessage(THREAD_ID, { text: 'hi' }).catch(() => undefined)
  const archive1 = api.archiveThread(THREAD_ID, true)
  rejectSend(new Error('send failed'))
  await Promise.all([sendPromise, archive1])
  expect(getArchive()).toBeUndefined()
  expect(emitted.at(-1)?.[0]).toMatchObject({
    entries: [{ id: THREAD_ID, extra: { isArchivedUpToOrder: null } }],
  })

  let resolveErroredSend!: (v: string) => void
  nativeAPI.sendMessage.mockReturnValueOnce(new Promise<string>(res => { resolveErroredSend = res }))
  const sendPromise2 = api.sendMessage(THREAD_ID, { text: 'hi2' })
  const archive2 = api.archiveThread(THREAD_ID, true)
  resolveErroredSend(JSON.stringify([makeMessage({ id: 'm-err', sortKey: Date.now(), isErrored: true })]))
  await Promise.all([sendPromise2, archive2])
  expect(getArchive()).toBeUndefined()

  let rejectReaction!: (err: Error) => void
  nativeAPI.addReaction.mockReturnValueOnce(new Promise<void>((_res, rej) => { rejectReaction = rej }))
  const reactPromise = api.addReaction(THREAD_ID, 'm0', 'heart').catch(() => undefined)
  const archive3 = api.archiveThread(THREAD_ID, true)
  rejectReaction(new Error('reaction failed'))
  await Promise.all([reactPromise, archive3])
  expect(getArchive()?.archivedAt).toBeDefined()
})

test('incoming reply during pending wait drops tracking so later send finish does not re-archive over reply', async () => {
  const { api, nativeAPI, emitted, emitFromSwift, getArchive } = await createHarness()
  const t0 = Date.now() - 20
  const pendingMsg = makeMessage({ id: 'm1', sortKey: t0, sendStatus: { status: 'PENDING' } })
  nativeAPI.getMessages.mockResolvedValue(JSON.stringify({ items: [pendingMsg], hasMore: false }))
  nativeAPI.getMessage.mockResolvedValue(JSON.stringify(pendingMsg))

  await api.archiveThread(THREAD_ID, true)
  const initialArchive = getArchive()!
  const initialCutoff = appleDateToMillisSinceEpoch(initialArchive.archivedAt)!
  emitted.length = 0

  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'upsert',
    objectIDs: { threadID: THREAD_ID },
    entries: [makeMessage({ id: 'r1', isSender: false, sortKey: initialCutoff + 100 })],
  }])
  expect(getArchive()).toEqual({ archivedAt: initialArchive.archivedAt })
  expect(emitted[0]).toHaveLength(1)

  emitted.length = 0
  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'update',
    objectIDs: { threadID: THREAD_ID },
    entries: [makeMessage({ id: 'm1', sortKey: initialCutoff + 500, sendStatus: null })],
  }])
  expect(getArchive()).toEqual({ archivedAt: initialArchive.archivedAt })
  expect(emitted[0]).toHaveLength(1)
})

test('reply arriving while archiveThread waits on pendingThreadWrites keeps cutoff at archive request time', async () => {
  const { api, nativeAPI, getArchive } = await createHarness()
  let resolveSend!: (v: string) => void
  nativeAPI.sendMessage.mockReturnValueOnce(new Promise<string>(res => { resolveSend = res }))

  const sendPromise = api.sendMessage(THREAD_ID, { text: 'slow' })
  const beforeArchive = Date.now()
  const archivePromise = api.archiveThread(THREAD_ID, true)
  await new Promise<void>(resolve => { setTimeout(resolve, 40) })
  const replySortKey = Date.now() + 200
  nativeAPI.getMessages.mockResolvedValueOnce(JSON.stringify({
    items: [makeMessage({ id: 'reply-mid-wait', isSender: false, sortKey: replySortKey })],
    hasMore: false,
  }))
  resolveSend(JSON.stringify([makeMessage({ id: 'm-sent', sortKey: beforeArchive })]))
  await Promise.all([sendPromise, archivePromise])

  const cutoff = appleDateToMillisSinceEpoch(getArchive()!.archivedAt)!
  expect(cutoff).toBeLessThan(replySortKey)
  expect(getArchive()?.unsentMessageIDs).toBeUndefined()
})

test('delayed incoming reply dated inside raised window restores original archive cutoff', async () => {
  const { api, nativeAPI, emitted, emitFromSwift, getArchive } = await createHarness()
  const t0 = Date.now() - 20
  const pendingMsg = makeMessage({ id: 'm1', sortKey: t0, sendStatus: { status: 'PENDING' } })
  nativeAPI.getMessages.mockResolvedValue(JSON.stringify({ items: [pendingMsg], hasMore: false }))
  nativeAPI.getMessage.mockResolvedValue(JSON.stringify(pendingMsg))

  await api.archiveThread(THREAD_ID, true)
  const initialCutoff = appleDateToMillisSinceEpoch(getArchive()!.archivedAt)!

  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'update',
    objectIDs: { threadID: THREAD_ID },
    entries: [makeMessage({ id: 'm1', sortKey: initialCutoff + 120_000, sendStatus: null })],
  }])
  expect(appleDateToMillisSinceEpoch(getArchive()!.archivedAt)).toBe(initialCutoff + 120_000)

  emitted.length = 0
  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'upsert',
    objectIDs: { threadID: THREAD_ID },
    entries: [makeMessage({ id: 'delayed-reply', isSender: false, sortKey: initialCutoff + 60_000 })],
  }])

  expect(appleDateToMillisSinceEpoch(getArchive()!.archivedAt)).toBe(initialCutoff)
  expect(getArchive()?.raisedFromArchivedAt).toBeUndefined()
  expect(emitted[0][0]).toMatchObject({
    objectName: 'thread',
    mutationType: 'update',
    entries: [{ id: THREAD_ID, extra: { isArchivedUpToOrder: initialCutoff, isArchivedUpto: null } }],
  })
})

test('read-only partial patch and pending hydration update keep tracking, while message delete drops deleted ID', async () => {
  const { api, nativeAPI, emitFromSwift, getArchive } = await createHarness()
  const t0 = Date.now() - 20
  const m1 = makeMessage({ id: 'm1', sortKey: t0, sendStatus: { status: 'PENDING' } })
  const m2 = makeMessage({ id: 'm2', sortKey: t0 + 1, sendStatus: { status: 'PENDING' } })
  nativeAPI.getMessages.mockResolvedValue(JSON.stringify({ items: [m1, m2], hasMore: false }))
  nativeAPI.getMessage.mockImplementation(async (_tid: string, id: string) => JSON.stringify(id === 'm1' ? m1 : m2))

  await api.archiveThread(THREAD_ID, true)
  expect(getArchive()?.unsentMessageIDs).toEqual(['m1', 'm2'])

  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'update',
    objectIDs: { threadID: THREAD_ID },
    entries: [{ id: 'm1', isDelivered: true }],
  }])
  expect(getArchive()?.unsentMessageIDs).toEqual(['m1', 'm2'])

  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'update',
    objectIDs: { threadID: THREAD_ID },
    entries: [makeMessage({ id: 'm1', sortKey: t0, sendStatus: { status: 'PENDING' } })],
  }])
  expect(getArchive()?.unsentMessageIDs).toEqual(['m1', 'm2'])

  emitFromSwift([{
    type: ServerEventType.STATE_SYNC,
    objectName: 'message',
    mutationType: 'delete',
    objectIDs: { threadID: THREAD_ID },
    entries: ['m2'],
  }])
  expect(getArchive()?.unsentMessageIDs).toEqual(['m1'])
})

test('getThreads startup reconciles settled, failed, event-raced, deleted, and transiently locked pending archives', async () => {
  const archivedAtMs = Date.now() - 10_000
  const archivedAt = makeAppleDate(new Date(archivedAtMs))

  const settledHarness = await createHarness({
    [THREAD_ID]: { archive: { archivedAt, unsentMessageIDs: ['m1'] } },
  })
  const settledMsg = makeMessage({ id: 'm1', sortKey: archivedAtMs + 4000, sendStatus: null })
  settledHarness.nativeAPI.getMessage.mockResolvedValue(JSON.stringify(settledMsg))
  settledHarness.nativeAPI.getMessages.mockResolvedValue(JSON.stringify({ items: [settledMsg], hasMore: false }))
  const page1 = await settledHarness.api.getThreads('normal')
  expect((page1.items[0].extra as { isArchivedUpToOrder?: number }).isArchivedUpToOrder).toBe(archivedAtMs + 4000)
  expect(settledHarness.getArchive()?.unsentMessageIDs).toBeUndefined()

  const failedHarness = await createHarness({
    [THREAD_ID]: { archive: { archivedAt, unsentMessageIDs: ['m1'] } },
  })
  const erroredMsg = makeMessage({ id: 'm1', sortKey: archivedAtMs - 10, isErrored: true, sendStatus: null })
  failedHarness.nativeAPI.getMessage.mockResolvedValue(JSON.stringify(erroredMsg))
  failedHarness.nativeAPI.getMessages.mockResolvedValue(JSON.stringify({ items: [erroredMsg], hasMore: false }))
  const page2 = await failedHarness.api.getThreads('normal')
  expect((page2.items[0].extra as { isArchivedUpToOrder?: number }).isArchivedUpToOrder).toBeUndefined()
  expect(failedHarness.getArchive()).toBeUndefined()

  const racedHarness = await createHarness({
    [THREAD_ID]: { archive: { archivedAt, unsentMessageIDs: ['m1'] } },
  })
  racedHarness.nativeAPI.startEventWatchingFromCurrentState.mockImplementationOnce(async () => {
    racedHarness.emitFromSwift([{
      type: ServerEventType.STATE_SYNC,
      objectName: 'message',
      mutationType: 'update',
      objectIDs: { threadID: THREAD_ID },
      entries: [makeMessage({ id: 'm1', sortKey: archivedAtMs + 7000, sendStatus: null })],
    }])
  })
  const page3 = await racedHarness.api.getThreads('normal')
  expect((page3.items[0].extra as { isArchivedUpToOrder?: number }).isArchivedUpToOrder).toBe(archivedAtMs + 7000)

  const lockedHarness = await createHarness({
    [THREAD_ID]: { archive: { archivedAt, unsentMessageIDs: ['m1'] } },
  })
  lockedHarness.nativeAPI.getThread.mockRejectedValueOnce(new Error('database is locked'))
  await lockedHarness.api.getThreads('normal')
  expect(lockedHarness.getArchive()?.unsentMessageIDs).toEqual(['m1'])
})
