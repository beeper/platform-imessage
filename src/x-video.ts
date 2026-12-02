import { Attachment, AttachmentType, Message, MessageID, MessageLink, Size, ThreadID, Tweet, texts } from '@textshq/platform-sdk'

const X_HOSTS = new Set([
  'x.com', 'www.x.com', 'mobile.x.com', 'm.x.com',
  'twitter.com', 'www.twitter.com', 'mobile.twitter.com', 'm.twitter.com',
])

const SYNDICATION_ENDPOINT = 'https://cdn.syndication.twimg.com/tweet-result'
const FETCH_USER_AGENT = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
const TWEET_ID_REGEX = /^\d{1,20}$/
const VARIANT_DIMS_REGEX = /\/(\d{2,5})x(\d{2,5})\//
const HTML_ENTITY_REGEX = /&(#x[0-9a-f]+|#\d+|amp|lt|gt|quot|apos);/gi

const MAX_PREFERRED_BITRATE = 12_000_000
const MAX_PREFERRED_PIXELS = 1920 * 1080
const MAX_CACHE_ENTRIES = 500
const MAX_REVISION_ENTRIES = 2000
const MAX_CONCURRENT_FETCHES = 4
const MAX_RESPONSE_BYTES = 1024 * 1024
const FETCH_TIMEOUT_MS = 8_000
const INLINE_WAIT_MS = 500
const POSITIVE_TTL_MS = 6 * 60 * 60 * 1000
const NEGATIVE_TTL_MS = 30 * 60 * 1000
const TRANSIENT_COOLDOWN_MS = 30 * 1000
const DEFAULT_RATE_LIMIT_MS = 60 * 1000
const MIN_RATE_LIMIT_MS = 10 * 1000
const MAX_RATE_LIMIT_MS = 5 * 60 * 1000

export type ResolvedXTweet = {
  id: string
  attachments: Attachment[]
  text: string
  timestamp?: Date
  user?: { name: string, username: string, imgURL?: string, isVerified?: boolean }
}

export type EmitMessageUpdate = (threadID: ThreadID, patch: Partial<Message> & { id: MessageID }) => void

const isRecord = (value: unknown): value is Record<string, unknown> =>
  Boolean(value) && typeof value === 'object' && !Array.isArray(value)

const isTrustedTwimgURL = (raw: unknown): raw is string => {
  if (typeof raw !== 'string' || !raw) return false
  try {
    const parsed = new URL(raw)
    if (parsed.protocol !== 'https:' || parsed.username || parsed.password) return false
    const host = parsed.hostname.toLowerCase()
    return host === 'twimg.com' || host.endsWith('.twimg.com')
  } catch {
    return false
  }
}

const decodeHTMLEntities = (text: string): string =>
  text.replace(HTML_ENTITY_REGEX, (match, entity: string) => {
    const lower = entity.toLowerCase()
    if (lower === 'amp') return '&'
    if (lower === 'lt') return '<'
    if (lower === 'gt') return '>'
    if (lower === 'quot') return '"'
    if (lower === 'apos') return "'"
    const code = lower.startsWith('#x')
      ? Number.parseInt(lower.slice(2), 16)
      : Number.parseInt(lower.slice(1), 10)
    return Number.isFinite(code) && code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : match
  })

const unquoteSummary = (text: string | undefined): string => {
  const trimmed = text?.trim() ?? ''
  return trimmed.startsWith('“') && trimmed.endsWith('”') && trimmed.length >= 2 ? trimmed.slice(1, -1) : trimmed
}

export const parseXStatusURL = (raw: string | undefined): { tweetID: string, username?: string, url: string } | null => {
  if (!raw) return null
  try {
    const parsed = new URL(raw)
    if ((parsed.protocol !== 'http:' && parsed.protocol !== 'https:') || parsed.username || parsed.password) return null
    if (!X_HOSTS.has(parsed.hostname.toLowerCase())) return null
    const segs = parsed.pathname.split('/').filter(Boolean)
    if (segs.length >= 4 && segs[0].toLowerCase() === 'i' && segs[1].toLowerCase() === 'web') {
      const kw = segs[2].toLowerCase()
      if ((kw === 'status' || kw === 'statuses') && TWEET_ID_REGEX.test(segs[3])) return { tweetID: segs[3], url: raw }
    }
    if (segs.length >= 3) {
      const kw = segs[1].toLowerCase()
      if ((kw === 'status' || kw === 'statuses') && TWEET_ID_REGEX.test(segs[2])) {
        return segs[0].toLowerCase() === 'i'
          ? { tweetID: segs[2], url: raw }
          : { tweetID: segs[2], username: segs[0], url: raw }
      }
    }
    return null
  } catch {
    return null
  }
}

const syndicationToken = (tweetID: string): string =>
  ((Number(tweetID) / 1e15) * Math.PI).toString(36).replace(/(0+|\.)/g, '')

const parseVariantSize = (rawURL: string): Size | undefined => {
  const match = rawURL.match(VARIANT_DIMS_REGEX)
  if (!match) return undefined
  const width = Number(match[1])
  const height = Number(match[2])
  return width > 0 && height > 0 ? { width, height } : undefined
}

const pickBestMp4Variant = (variants: unknown): { url: string, size?: Size } | null => {
  if (!Array.isArray(variants)) return null
  const mp4s = variants.flatMap(item => {
    if (!isRecord(item)) return []
    const rawType = typeof item.content_type === 'string' ? item.content_type : typeof item.type === 'string' ? item.type : ''
    if (rawType.toLowerCase().split(';', 1)[0].trim() !== 'video/mp4') return []
    const rawURL = typeof item.url === 'string' ? item.url : typeof item.src === 'string' ? item.src : ''
    if (!isTrustedTwimgURL(rawURL)) return []
    const bitrate = typeof item.bitrate === 'number' && Number.isFinite(item.bitrate) && item.bitrate > 0 ? item.bitrate : 0
    return [{ url: rawURL, bitrate, size: parseVariantSize(rawURL) }]
  })
  if (!mp4s.length) return null

  const pickByScore = <T>(items: T[], score: (item: T) => number, cap: number): T => {
    const within = items.filter(item => score(item) <= cap)
    const pool = within.length ? within : items
    return pool.reduce((best, item) => ((within.length ? score(item) > score(best) : score(item) < score(best)) ? item : best))
  }

  const withBitrate = mp4s.filter(v => v.bitrate > 0)
  if (withBitrate.length) {
    const chosen = pickByScore(withBitrate, v => v.bitrate, MAX_PREFERRED_BITRATE)
    return { url: chosen.url, size: chosen.size }
  }
  const withDims = mp4s.filter((v): v is { url: string, bitrate: number, size: Size } => Boolean(v.size))
  if (withDims.length) {
    const chosen = pickByScore(withDims, v => v.size.width * v.size.height, MAX_PREFERRED_PIXELS)
    return { url: chosen.url, size: chosen.size }
  }
  const last = mp4s[mp4s.length - 1]
  return { url: last.url, size: last.size }
}

const resolveSize = (originalInfo: unknown, aspectRatio: unknown, variantSize?: Size): Size | undefined => {
  if (isRecord(originalInfo)) {
    const width = Number(originalInfo.width)
    const height = Number(originalInfo.height)
    if (Number.isFinite(width) && Number.isFinite(height) && width > 0 && height > 0) return { width, height }
  }
  if (variantSize) return variantSize
  if (Array.isArray(aspectRatio) && aspectRatio.length >= 2) {
    const w = Number(aspectRatio[0])
    const h = Number(aspectRatio[1])
    if (Number.isFinite(w) && Number.isFinite(h) && w > 0 && h > 0) {
      return { width: 1280, height: Math.max(1, Math.round((1280 * h) / w)) }
    }
  }
  return undefined
}

const extractAttachments = (tweetID: string, data: Record<string, unknown>): Attachment[] | null => {
  if (Array.isArray(data.mediaDetails) && data.mediaDetails.length > 0) {
    const attachments: Attachment[] = []
    let hasVideo = false
    data.mediaDetails.forEach((item, index) => {
      if (!isRecord(item)) return
      const mediaType = typeof item.type === 'string' ? item.type : ''
      if (mediaType === 'video' || mediaType === 'animated_gif') {
        const videoInfo = isRecord(item.video_info) ? item.video_info : undefined
        const variant = pickBestMp4Variant(videoInfo?.variants)
        if (!variant) return
        hasVideo = true
        const duration = typeof videoInfo?.duration_millis === 'number' && Number.isFinite(videoInfo.duration_millis) && videoInfo.duration_millis > 0
          ? videoInfo.duration_millis
          : undefined
        attachments.push({
          id: `x-media:${tweetID}:${index}:v`,
          type: AttachmentType.VIDEO,
          srcURL: variant.url,
          mimeType: 'video/mp4',
          fileName: `${tweetID}${index > 0 ? `-${index}` : ''}.mp4`,
          posterImg: isTrustedTwimgURL(item.media_url_https) ? item.media_url_https : undefined,
          size: resolveSize(item.original_info, videoInfo?.aspect_ratio, variant.size),
          isGif: mediaType === 'animated_gif',
          ...(duration ? { extra: { duration } } : {}),
        })
      } else if (mediaType === 'photo' && isTrustedTwimgURL(item.media_url_https)) {
        attachments.push({
          id: `x-media:${tweetID}:${index}:i`,
          type: AttachmentType.IMG,
          srcURL: item.media_url_https,
          mimeType: 'image/jpeg',
          fileName: `${tweetID}-${index}.jpg`,
          size: resolveSize(item.original_info, undefined),
        })
      }
    })
    if (hasVideo) return attachments
  }

  if (isRecord(data.video)) {
    const variant = pickBestMp4Variant(data.video.variants)
    if (variant) {
      const duration = typeof data.video.durationMs === 'number' && Number.isFinite(data.video.durationMs) && data.video.durationMs > 0
        ? data.video.durationMs
        : undefined
      return [{
        id: `x-media:${tweetID}:0:v`,
        type: AttachmentType.VIDEO,
        srcURL: variant.url,
        mimeType: 'video/mp4',
        fileName: `${tweetID}.mp4`,
        posterImg: isTrustedTwimgURL(data.video.poster) ? data.video.poster : undefined,
        size: resolveSize(undefined, data.video.aspectRatio, variant.size),
        isGif: false,
        ...(duration ? { extra: { duration } } : {}),
      }]
    }
  }
  return null
}

const formatTweetText = (rawText: string, entities: unknown, mediaDetails: unknown): string => {
  if (!rawText) return ''
  let result = rawText
  if (isRecord(entities) && Array.isArray(entities.urls)) {
    for (const item of entities.urls) {
      if (isRecord(item) && typeof item.url === 'string' && item.url && typeof item.expanded_url === 'string' && item.expanded_url) {
        result = result.split(item.url).join(item.expanded_url)
      }
    }
  }
  if (Array.isArray(mediaDetails)) {
    for (const item of mediaDetails) {
      if (isRecord(item) && typeof item.url === 'string' && item.url) {
        result = result.split(item.url).join('')
      }
    }
  }
  return decodeHTMLEntities(result).trim()
}

export const parseSyndicationPayload = (tweetID: string, payload: unknown): ResolvedXTweet | null => {
  if (!isRecord(payload) || payload.__typename === 'TweetTombstone') return null
  const id = typeof payload.id_str === 'string' && TWEET_ID_REGEX.test(payload.id_str) ? payload.id_str : tweetID
  const attachments = extractAttachments(id, payload)
  if (!attachments) return null

  const text = formatTweetText(typeof payload.text === 'string' ? payload.text : '', payload.entities, payload.mediaDetails)
  const parsedDate = typeof payload.created_at === 'string' && payload.created_at ? new Date(payload.created_at) : undefined
  const timestamp = parsedDate && !Number.isNaN(parsedDate.getTime()) ? parsedDate : undefined

  let user: ResolvedXTweet['user']
  if (isRecord(payload.user)) {
    const username = typeof payload.user.screen_name === 'string' ? payload.user.screen_name.trim() : ''
    const name = typeof payload.user.name === 'string' ? payload.user.name.trim() : ''
    if (username || name) {
      user = {
        name: name || username,
        username: username || name,
        imgURL: isTrustedTwimgURL(payload.user.profile_image_url_https) ? payload.user.profile_image_url_https : undefined,
        isVerified: payload.user.is_blue_verified === true || payload.user.verified === true,
      }
    }
  }
  return { id, attachments, text, timestamp, user }
}

const isPlaceholderUsername = (username: string | undefined): boolean => {
  const normalized = username?.toLowerCase()
  return !normalized || normalized === 'i' || normalized === 'i/web'
}

const tweetHasVideo = (tweet: Tweet): boolean =>
  Boolean(tweet.attachments?.some(a => a.type === AttachmentType.VIDEO))

const tweetIDForTweet = (tweet: Tweet): string | null =>
  parseXStatusURL(tweet.url)?.tweetID ?? (TWEET_ID_REGEX.test(tweet.id) ? tweet.id : null)

const buildTweetFromLink = (resolved: ResolvedXTweet, link: MessageLink, parsed: { tweetID: string, username?: string, url: string }): Tweet => {
  const username = resolved.user?.username || (!isPlaceholderUsername(parsed.username) ? parsed.username : undefined) || 'x'
  const fallbackName = link.title?.split(' on ')[0]?.trim() || username
  const fallbackAvatar = link.favicon && !link.favicon.startsWith('asset://') ? link.favicon : ''
  return {
    id: resolved.id,
    user: {
      imgURL: resolved.user?.imgURL || fallbackAvatar,
      name: resolved.user?.name || fallbackName,
      username,
      isVerified: resolved.user?.isVerified,
    },
    text: unquoteSummary(link.summary) || resolved.text,
    timestamp: resolved.timestamp,
    url: parsed.url,
    attachments: resolved.attachments,
  }
}

const enrichTweet = (tweet: Tweet, resolved: ResolvedXTweet): Tweet => ({
  ...tweet,
  user: {
    ...tweet.user,
    imgURL: tweet.user.imgURL || resolved.user?.imgURL || '',
    name: tweet.user.name || resolved.user?.name || tweet.user.username,
    username: isPlaceholderUsername(tweet.user.username) && resolved.user?.username ? resolved.user.username : tweet.user.username,
    isVerified: tweet.user.isVerified ?? resolved.user?.isVerified,
  },
  text: tweet.text || resolved.text,
  timestamp: tweet.timestamp ?? resolved.timestamp,
  attachments: resolved.attachments,
})

const collectTargetTweetIDs = (message: Partial<Message>): string[] => {
  if (message.isDeleted || message.isAction) return []
  const ids = new Set<string>()
  const existing = new Set<string>()
  for (const tweet of message.tweets ?? []) {
    const tweetID = tweetIDForTweet(tweet)
    if (!tweetID) continue
    existing.add(tweetID)
    if (!tweetHasVideo(tweet)) ids.add(tweetID)
  }
  for (const link of message.links ?? []) {
    const parsed = parseXStatusURL(link.originalURL || link.url)
    if (parsed && !existing.has(parsed.tweetID)) ids.add(parsed.tweetID)
  }
  return [...ids]
}

const applyResolvedToMessage = <M extends Partial<Message>>(
  message: M,
  resolvedByID: Map<string, ResolvedXTweet>,
): { message: M, changed: boolean, patch?: Partial<Message> & { id: MessageID } } => {
  if (message.isDeleted || message.isAction || resolvedByID.size === 0) return { message, changed: false }
  let changed = false
  let linksChanged = false
  const seen = new Set<string>()
  const nextTweets: Tweet[] = []

  for (const tweet of message.tweets ?? []) {
    const tweetID = tweetIDForTweet(tweet)
    const resolved = tweetID && !tweetHasVideo(tweet) ? resolvedByID.get(tweetID) : undefined
    const next = resolved ? enrichTweet(tweet, resolved) : tweet
    if (resolved) changed = true
    nextTweets.push(next)
    seen.add(next.id)
    if (tweetID) seen.add(tweetID)
  }

  let nextLinks: MessageLink[] | undefined = message.links
  if (message.links?.length) {
    const kept: MessageLink[] = []
    for (const link of message.links) {
      const parsed = parseXStatusURL(link.originalURL || link.url)
      const resolved = parsed ? resolvedByID.get(parsed.tweetID) : undefined
      if (parsed && resolved) {
        if (!seen.has(resolved.id) && !seen.has(parsed.tweetID)) {
          nextTweets.push(buildTweetFromLink(resolved, link, parsed))
          seen.add(resolved.id)
          seen.add(parsed.tweetID)
        }
        changed = true
        linksChanged = true
      } else {
        kept.push(link)
      }
    }
    if (linksChanged) nextLinks = kept
  }

  if (!changed) return { message, changed: false }
  let attachmentsChanged = false
  let nextAttachments = message.attachments
  if (linksChanged && nextLinks?.length === 0 && message.attachments?.length) {
    const filtered = message.attachments.filter(att => !att.fileName?.toLowerCase().endsWith('.pluginpayloadattachment'))
    if (filtered.length !== message.attachments.length) {
      nextAttachments = filtered
      attachmentsChanged = true
    }
  }
  const extra = {
    tweets: nextTweets,
    ...(linksChanged ? { links: nextLinks } : {}),
    ...(attachmentsChanged ? { attachments: nextAttachments } : {}),
  }
  return {
    message: { ...message, ...extra },
    changed: true,
    patch: message.id ? { id: message.id, ...extra } : undefined,
  }
}

const parseRetryAfterMs = (header: string | null): number => {
  if (!header) return DEFAULT_RATE_LIMIT_MS
  const seconds = Number(header)
  const raw = Number.isFinite(seconds) && seconds > 0 ? seconds * 1000 : Date.parse(header) - Date.now()
  return Number.isFinite(raw) && raw > 0 ? Math.min(MAX_RATE_LIMIT_MS, Math.max(MIN_RATE_LIMIT_MS, raw)) : DEFAULT_RATE_LIMIT_MS
}

const readBodyWithLimit = async (response: Response, maxBytes: number): Promise<string | null> => {
  const len = Number(response.headers.get('content-length'))
  if (Number.isFinite(len) && len > maxBytes) {
    await response.body?.cancel().catch(() => {})
    return null
  }
  if (!response.body) {
    const text = await response.text()
    return Buffer.byteLength(text, 'utf8') <= maxBytes ? text : null
  }
  const reader = response.body.getReader()
  const chunks: Uint8Array[] = []
  let total = 0
  try {
    for (;;) {
      const { done, value } = await reader.read()
      if (done) break
      if (!value) continue
      total += value.byteLength
      if (total > maxBytes) {
        await reader.cancel().catch(() => {})
        return null
      }
      chunks.push(value)
    }
  } finally {
    reader.releaseLock()
  }
  return Buffer.concat(chunks).toString('utf8')
}

export const hasXVideoContentFields = (entry: Partial<Message>): boolean =>
  'tweets' in entry || 'links' in entry || 'isDeleted' in entry || 'isAction' in entry

const revKey = (threadID: ThreadID, messageID: MessageID): string => `${threadID}\0${messageID}`

export class XVideoResolver {
  private cache = new Map<string, { value: ResolvedXTweet | null, expiresAt: number }>()

  private inFlight = new Map<string, Promise<ResolvedXTweet | null>>()

  private revisions = new Map<string, number>()

  private revCounter = 0

  private activeFetches = 0

  private fetchQueue: (() => void)[] = []

  private rateLimitedUntil = 0

  private abortController = new AbortController()

  private disposed = false

  constructor(private readonly fetchImpl: typeof fetch = globalThis.fetch) {}

  reset() {
    this.dispose()
    this.disposed = false
    this.abortController = new AbortController()
  }

  dispose() {
    this.disposed = true
    this.abortController.abort()
    this.fetchQueue.splice(0)
    this.inFlight.clear()
    this.revisions.clear()
  }

  invalidateMessage(threadID: ThreadID, messageID: MessageID) {
    if (this.revisions.has(revKey(threadID, messageID))) this.bumpRevision(threadID, messageID)
  }

  invalidateThread(threadID: ThreadID) {
    const prefix = `${threadID}\0`
    for (const key of this.revisions.keys()) {
      if (key.startsWith(prefix)) this.revisions.delete(key)
    }
  }

  private bumpRevision(threadID: ThreadID, messageID: MessageID): number {
    const key = revKey(threadID, messageID)
    this.revCounter += 1
    this.revisions.delete(key)
    this.revisions.set(key, this.revCounter)
    if (this.revisions.size > MAX_REVISION_ENTRIES) {
      const oldest = this.revisions.keys().next().value
      if (oldest !== undefined) this.revisions.delete(oldest)
    }
    return this.revCounter
  }

  private getCached(tweetID: string): { hit: true, value: ResolvedXTweet | null } | { hit: false } {
    const entry = this.cache.get(tweetID)
    if (!entry) return { hit: false }
    if (Date.now() >= entry.expiresAt) {
      this.cache.delete(tweetID)
      return { hit: false }
    }
    this.cache.delete(tweetID)
    this.cache.set(tweetID, entry)
    return { hit: true, value: entry.value }
  }

  private setCached(tweetID: string, value: ResolvedXTweet | null, ttlMs: number) {
    this.cache.delete(tweetID)
    this.cache.set(tweetID, { value, expiresAt: Date.now() + ttlMs })
    if (this.cache.size > MAX_CACHE_ENTRIES) {
      const oldest = this.cache.keys().next().value
      if (oldest !== undefined) this.cache.delete(oldest)
    }
  }

  private acquireSlot(): Promise<boolean> {
    if (this.disposed) return Promise.resolve(false)
    if (this.activeFetches < MAX_CONCURRENT_FETCHES) {
      this.activeFetches += 1
      return Promise.resolve(true)
    }
    return new Promise(resolve => {
      const { fetchQueue } = this
      const wake = () => {
        this.abortController.signal.removeEventListener('abort', onAbort)
        if (this.disposed) {
          resolve(false)
          return
        }
        this.activeFetches += 1
        resolve(true)
      }
      function onAbort() {
        const idx = fetchQueue.indexOf(wake)
        if (idx !== -1) fetchQueue.splice(idx, 1)
        resolve(false)
      }
      this.abortController.signal.addEventListener('abort', onAbort, { once: true })
      this.fetchQueue.push(wake)
    })
  }

  private releaseSlot() {
    this.activeFetches = Math.max(0, this.activeFetches - 1)
    this.fetchQueue.shift()?.()
  }

  private async fetchTweet(tweetID: string): Promise<ResolvedXTweet | null> {
    if (this.disposed || typeof this.fetchImpl !== 'function' || Date.now() < this.rateLimitedUntil) return null
    if (!(await this.acquireSlot())) return null

    const resolverController = this.abortController
    const reqController = new AbortController()
    const onDispose = () => reqController.abort()
    resolverController.signal.addEventListener('abort', onDispose, { once: true })
    const timer = setTimeout(() => reqController.abort(), FETCH_TIMEOUT_MS)

    try {
      if (Date.now() < this.rateLimitedUntil) return null
      const url = `${SYNDICATION_ENDPOINT}?id=${encodeURIComponent(tweetID)}&lang=en&token=${encodeURIComponent(syndicationToken(tweetID))}`
      const response = await this.fetchImpl(url, {
        method: 'GET',
        redirect: 'error',
        signal: reqController.signal,
        headers: { Accept: 'application/json', 'User-Agent': FETCH_USER_AGENT },
      })
      if (response.status === 429) {
        this.rateLimitedUntil = Date.now() + parseRetryAfterMs(response.headers.get('retry-after'))
        return null
      }
      if (response.status === 400 || response.status === 404 || response.status === 410) {
        this.setCached(tweetID, null, NEGATIVE_TTL_MS)
        return null
      }
      if (!response.ok) {
        this.setCached(tweetID, null, TRANSIENT_COOLDOWN_MS)
        return null
      }
      const rawBody = await readBodyWithLimit(response, MAX_RESPONSE_BYTES)
      if (!rawBody) {
        this.setCached(tweetID, null, NEGATIVE_TTL_MS)
        return null
      }
      const resolved = parseSyndicationPayload(tweetID, JSON.parse(rawBody))
      this.setCached(tweetID, resolved, resolved ? POSITIVE_TTL_MS : NEGATIVE_TTL_MS)
      return resolved
    } catch {
      if (!this.disposed && !resolverController.signal.aborted) this.setCached(tweetID, null, TRANSIENT_COOLDOWN_MS)
      return null
    } finally {
      clearTimeout(timer)
      resolverController.signal.removeEventListener('abort', onDispose)
      this.releaseSlot()
    }
  }

  private resolveTweet(tweetID: string): Promise<ResolvedXTweet | null> {
    const cached = this.getCached(tweetID)
    if (cached.hit) return Promise.resolve(cached.value)
    const existing = this.inFlight.get(tweetID)
    if (existing) return existing
    const promise = this.fetchTweet(tweetID).finally(() => {
      if (this.inFlight.get(tweetID) === promise) this.inFlight.delete(tweetID)
    })
    this.inFlight.set(tweetID, promise)
    return promise
  }

  private applyCached<M extends Partial<Message>>(message: M): { message: M, uncachedIDs: string[] } {
    const targetIDs = collectTargetTweetIDs(message)
    if (!targetIDs.length) return { message, uncachedIDs: [] }
    const resolvedByID = new Map<string, ResolvedXTweet>()
    const uncachedIDs: string[] = []
    for (const tweetID of targetIDs) {
      const cached = this.getCached(tweetID)
      if (cached.hit) {
        if (cached.value) resolvedByID.set(tweetID, cached.value)
      } else {
        uncachedIDs.push(tweetID)
      }
    }
    return { message: applyResolvedToMessage(message, resolvedByID).message, uncachedIDs }
  }

  enrichMessagesSynchronously<M extends Message>(messages: M[]): M[] {
    return messages.map(message => this.applyCached(message).message)
  }

  private scheduleEmit(
    threadID: ThreadID,
    message: Partial<Message> & { id: MessageID },
    pendingIDs: string[],
    revision: number,
    emitUpdate: EmitMessageUpdate,
  ) {
    const key = revKey(threadID, message.id)
    void Promise.all(pendingIDs.map(async tweetID => [tweetID, await this.resolveTweet(tweetID)] as const))
      .then(results => {
        if (this.disposed || this.revisions.get(key) !== revision) return
        const resolvedByID = new Map<string, ResolvedXTweet>()
        for (const [tweetID, resolved] of results) {
          if (resolved) resolvedByID.set(tweetID, resolved)
        }
        const outcome = applyResolvedToMessage(message, resolvedByID)
        if (outcome.changed && outcome.patch) emitUpdate(threadID, outcome.patch)
      })
      .catch(error => {
        texts.error('imsg: failed to emit X video update:', error)
      })
  }

  async enrichMessages<M extends Message>(
    threadID: ThreadID | undefined,
    messages: M[],
    emitUpdate?: EmitMessageUpdate,
  ): Promise<M[]> {
    const entries = messages.map(message => {
      const effectiveThreadID = threadID ?? message.threadID
      const { message: cachedMessage, uncachedIDs } = this.applyCached(message)
      const revision = effectiveThreadID && uncachedIDs.length && emitUpdate
        ? this.bumpRevision(effectiveThreadID, message.id)
        : 0
      return { threadID: effectiveThreadID, message: cachedMessage, uncachedIDs, revision }
    })

    const allUncachedIDs = new Set(entries.flatMap(entry => entry.uncachedIDs))
    if (allUncachedIDs.size === 0) return entries.map(entry => entry.message)

    const settledIDs = new Set<string>()
    const resolvedInline = new Map<string, ResolvedXTweet>()
    const resolutions = [...allUncachedIDs].map(tweetID =>
      this.resolveTweet(tweetID).then(resolved => {
        settledIDs.add(tweetID)
        if (resolved) resolvedInline.set(tweetID, resolved)
      }))

    let timer: ReturnType<typeof setTimeout> | undefined
    await Promise.race([
      Promise.allSettled(resolutions),
      new Promise<void>(resolve => {
        timer = setTimeout(resolve, INLINE_WAIT_MS)
      }),
    ])
    if (timer) clearTimeout(timer)

    return entries.map(entry => {
      if (!entry.uncachedIDs.length) return entry.message
      const resolvedNow = new Map<string, ResolvedXTweet>()
      const stillPending: string[] = []
      for (const tweetID of entry.uncachedIDs) {
        if (settledIDs.has(tweetID)) {
          const resolved = resolvedInline.get(tweetID)
          if (resolved) resolvedNow.set(tweetID, resolved)
        } else {
          stillPending.push(tweetID)
        }
      }
      const outcome = applyResolvedToMessage(entry.message, resolvedNow)
      if (stillPending.length && entry.threadID && emitUpdate && this.revisions.get(revKey(entry.threadID, entry.message.id)) === entry.revision) {
        this.scheduleEmit(entry.threadID, outcome.message, stillPending, entry.revision, emitUpdate)
      }
      return outcome.message
    })
  }

  enrichEventEntries<M extends Partial<Message> & { id: MessageID }>(
    threadID: ThreadID,
    entries: M[],
    isPartialUpdate: boolean,
    emitUpdate: EmitMessageUpdate,
  ): M[] {
    return entries.map(entry => {
      if (isPartialUpdate && !hasXVideoContentFields(entry)) return entry
      const key = revKey(threadID, entry.id)
      const hasExistingRevision = this.revisions.has(key)
      if (entry.isDeleted || entry.isAction) {
        if (hasExistingRevision) this.bumpRevision(threadID, entry.id)
        return entry
      }
      const { message, uncachedIDs } = this.applyCached(entry)
      if (uncachedIDs.length) {
        const revision = this.bumpRevision(threadID, entry.id)
        this.scheduleEmit(threadID, message, uncachedIDs, revision, emitUpdate)
      } else if (hasExistingRevision) {
        this.bumpRevision(threadID, entry.id)
      }
      return message
    })
  }
}
