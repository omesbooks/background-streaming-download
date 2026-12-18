const { createHash, randomBytes } = require('node:crypto');
const { mkdir, open, readFile, rename, unlink, writeFile } = require('node:fs/promises');
const path = require('node:path');
const { setTimeout: wait } = require('node:timers/promises');

const api = 'https://youtube.googleapis.com';
const uploadPath = '/upload/youtube/v3/videos';

async function saveState(file, state) {
  const temp = `${file}.${randomBytes(6).toString('hex')}.tmp`;
  try {
    await writeFile(temp, JSON.stringify(state), { flag: 'wx', mode: 0o600 });
    await rename(temp, file);
  } finally {
    await unlink(temp).catch((error) => {
      if (error.code !== 'ENOENT') throw error;
    });
  }
}

async function loadState(file) {
  try {
    return JSON.parse(await readFile(file, 'utf8'));
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    return {};
  }
}

async function readResponse(response) {
  const data = await response.json().catch(() => ({}));
  if (!response.ok) {
    const reason = data.error?.errors?.[0]?.reason ?? data.error?.status;
    const detail = typeof reason === 'string' && /^[\w-]+$/.test(reason) ? `, ${reason}` : '';
    throw new Error(`YouTube upload request failed (HTTP ${response.status}${detail}).`);
  }
  return data;
}

function validateSession(location) {
  const url = new URL(location ?? '', api);
  if (url.protocol !== 'https:' || !['youtube.googleapis.com', 'www.googleapis.com'].includes(url.hostname) ||
      url.port || url.username || url.password || url.pathname !== uploadPath || !url.searchParams.has('upload_id')) {
    throw new Error('YouTube did not return a valid resumable upload URL.');
  }
  return url.href;
}

function sourceCredit(clip) {
  return clip.sourceType === 'viralhog'
    ? { name: 'ViralHog', url: `https://viralhog.com/watch/file/${clip.source}` }
    : { name: 'Douyin', url: `https://www.douyin.com/video/${clip.source}` };
}

function sourceKey(clip) {
  return `${clip.sourceType ?? 'douyin'}-${clip.source}`;
}

async function beginUpload(request, clip, length, privacy) {
  const credit = sourceCredit(clip);
  const description = [clip.description, `ต้นฉบับจาก ${credit.name}\n${credit.url}`];
  if (clip.hashtags) description.push(clip.hashtags.join(' '));
  const audioLanguage = clip.defaultAudioLanguage ?? (clip.sourceType === 'viralhog' ? undefined : 'zh');
  const response = await request(`${api}${uploadPath}?part=snippet,status&uploadType=resumable`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json; charset=UTF-8',
      'X-Upload-Content-Type': 'video/mp4',
      'X-Upload-Content-Length': String(length),
    },
    body: JSON.stringify({
      snippet: {
        title: clip.title,
        description: description.join('\n\n'),
        categoryId: '22',
        defaultLanguage: 'th',
        ...(audioLanguage ? { defaultAudioLanguage: audioLanguage } : {}),
        ...(clip.tags ? { tags: clip.tags } : {}),
      },
      status: { privacyStatus: privacy, selfDeclaredMadeForKids: false },
    }),
  });
  if (!response.ok) await readResponse(response);
  return validateSession(response.headers.get('location'));
}

async function sendVideo(request, session, bytes, resume) {
  const total = bytes.length;
  let offset = 0;
  for (let attempt = 0; attempt < 5; attempt += 1) {
    let response;
    try {
      if (resume) {
        response = await request(session, {
          method: 'PUT',
          headers: { 'Content-Length': '0', 'Content-Range': `bytes */${total}` },
        });
        if (response.status !== 308 && response.status < 500) return await readResponse(response);
        if (response.status === 308) {
          const range = response.headers.get('range');
          const match = range?.match(/^bytes=0-(\d+)$/);
          if (range && !match) throw new Error('Unexpected upload range from YouTube.');
          offset = match ? Number(match[1]) + 1 : 0;
        }
      }
      if ((!response || response.status === 308) && offset < total) {
        response = await request(session, {
          method: 'PUT',
          headers: {
            'Content-Type': 'video/mp4',
            'Content-Length': String(total - offset),
            'Content-Range': `bytes ${offset}-${total - 1}/${total}`,
          },
          body: bytes.subarray(offset),
        }, 90_000);
        if (response.status !== 308 && response.status < 500) return await readResponse(response);
      }
    } catch (error) {
      if (!(error instanceof TypeError) && error.name !== 'TimeoutError') throw error;
    }
    resume = true;
    await wait((attempt + 1) * 2000);
  }
  throw new Error('Upload outcome is pending. Rerun to resume the existing upload session.');
}

async function getStatus(request, id, channelId, privacy, clip, verifyMetadata) {
  const url = new URL('/youtube/v3/videos', api);
  url.search = new URLSearchParams({ part: 'snippet,status,processingDetails', id });
  const body = await readResponse(await request(url));
  const [video] = body.items ?? [];
  if (!video || video.snippet.channelId !== channelId) {
    throw new Error('Could not confirm this upload on the authorized channel.');
  }
  console.log(JSON.stringify({
    id,
    title: video.snippet.title,
    privacy: video.status.privacyStatus,
    uploadStatus: video.status.uploadStatus,
    processingStatus: video.processingDetails?.processingStatus,
    tagCount: video.snippet.tags?.length ?? 0,
  }));
  if (video.status.privacyStatus !== privacy) {
    throw new Error(`YouTube did not confirm the requested ${privacy} visibility for ${id}.`);
  }
  const processed = video.status.uploadStatus === 'processed' || video.processingDetails?.processingStatus === 'succeeded';
  if (verifyMetadata && processed) {
    const savedTags = new Set(video.snippet.tags ?? []);
    const description = video.snippet.description ?? '';
    if (!description.includes(sourceCredit(clip).url) ||
        (clip.hashtags && description.trimEnd().split(/\r?\n/u).at(-1) !== clip.hashtags.join(' ')) ||
        (clip.tags && (savedTags.size !== clip.tags.length || clip.tags.some(tag => !savedTags.has(tag))))) {
      throw new Error(`YouTube metadata for ${id} differs from the source credit, tags or hashtags in the manifest.`);
    }
  }
}

async function loadClips(manifest) {
  const entries = JSON.parse(await readFile(manifest, 'utf8'));
  if (!Array.isArray(entries) || !entries.length || entries.some(clip =>
    !clip || typeof clip.file !== 'string' || !/^[\w.-]+\.mp4$/i.test(clip.file) ||
    typeof clip.title !== 'string' || !clip.title.trim() || [...clip.title].length > 100 ||
    typeof clip.description !== 'string' || typeof clip.source !== 'string' ||
    (clip.sourceType === 'viralhog' ? !/^\d{1,24}$/.test(clip.source)
      : ![undefined, 'douyin'].includes(clip.sourceType) || !/^\d{16,20}$/.test(clip.source))
  )) {
    throw new Error('Expected entries with a local MP4 filename, title, description, and Douyin or ViralHog video ID.');
  }
  if (new Set(entries.map(clip => clip.file.toLowerCase())).size !== entries.length ||
      new Set(entries.map(sourceKey)).size !== entries.length) {
    throw new Error('The batch includes a duplicate file or source.');
  }
  if (entries.some(({ tags }) => tags !== undefined && (
    !Array.isArray(tags) || !tags.length || tags.some(tag => typeof tag !== 'string' || !tag.trim() || tag !== tag.trim() || /[,<>\r\n]/u.test(tag)) ||
    new Set(tags.map(tag => tag.toLowerCase())).size !== tags.length ||
    tags.reduce((length, tag) => length + [...tag].length + (/\s/u.test(tag) ? 2 : 0), tags.length - 1) > 500
  ))) throw new Error('Use unique, non-empty tags within YouTube’s 500-character limit.');
  if (entries.some(({ hashtags }) => hashtags !== undefined && (
    !Array.isArray(hashtags) || !hashtags.length || hashtags.length > 60 ||
    hashtags.some(tag => typeof tag !== 'string' || !/^#[\p{L}\p{M}\p{N}_]+$/u.test(tag)) ||
    new Set(hashtags.map(tag => tag.toLowerCase())).size !== hashtags.length
  ))) throw new Error('Use unique hashtags beginning with # and containing no spaces.');
  if (entries.some(({ defaultAudioLanguage }) => defaultAudioLanguage !== undefined &&
    (typeof defaultAudioLanguage !== 'string' || !/^[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$/u.test(defaultAudioLanguage)))) {
    throw new Error('Use a valid audio language code.');
  }
  return entries;
}

async function runBatch({ channelId, accessToken, stateDir, checkOnly, manifest, privacy }) {
  if (!['private', 'public'].includes(privacy)) throw new Error('Invalid visibility.');
  const entries = await loadClips(manifest);
  const directory = path.dirname(path.resolve(manifest));
  const files = await Promise.all(entries.map(async (clip) => {
    const bytes = await readFile(path.join(directory, clip.file));
    if (!bytes.length) throw new Error(`Empty video file: ${clip.file}`);
    return { clip, bytes, hash: createHash('sha256').update(bytes).digest('hex') };
  }));
  const request = (url, options = {}, timeout = 20_000) => fetch(url, {
    ...options,
    headers: { ...options.headers, Authorization: `Bearer ${accessToken}` },
    redirect: 'manual',
    signal: AbortSignal.timeout(timeout),
  });
  await mkdir(stateDir, { recursive: true });
  const lockPath = path.join(stateDir, `${channelId}.lock`);
  const lock = await open(lockPath, 'wx');
  try {
    for (const { clip, bytes, hash } of files) {
      const stateFile = path.join(stateDir, `${channelId}-${sourceKey(clip)}.json`);
      let state = await loadState(stateFile);
      if (!state.id && !checkOnly) {
        if (state.session && state.privacy !== privacy) {
          throw new Error(`Resume ${clip.file} using the original visibility, ${state.privacy}.`);
        }
        if (state.session && state.hash && state.hash !== hash) {
          throw new Error(`Original file is required to resume ${clip.file}.`);
        }
        console.log(`Uploading ${privacy} video: ${clip.file}`);
        const resume = Boolean(state.session);
        const session = resume ? validateSession(state.session) : await beginUpload(request, clip, bytes.length, privacy);
        if (!resume) await saveState(stateFile, { session, hash, privacy });
        const uploaded = await sendVideo(request, session, bytes, resume);
        if (!/^[\w-]{11}$/.test(uploaded.id ?? '')) {
          throw new Error('YouTube did not return a video ID. The existing session was retained.');
        }
        state = { id: uploaded.id };
        await saveState(stateFile, state);
      }
      if (state.id) {
        await getStatus(request, state.id, channelId, privacy, clip, checkOnly);
      } else {
        console.log(`No completed upload recorded for ${clip.file}.`);
      }
    }
  } finally {
    await lock.close();
    await unlink(lockPath);
  }
}

module.exports = { runBatch };
