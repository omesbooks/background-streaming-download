import { spawn, spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, rename, rm, rmdir, stat } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { parseArgs } from 'node:util';

const { values } = parseArgs({
    options: {
        url: { type: 'string' },
        destination: { type: 'string' },
        'mdm-cli': { type: 'string' },
        connections: { type: 'string', default: '8' },
        inspect: { type: 'boolean', default: false },
    },
});

function safeMessage(message) {
    return String(message).replace(/https?:\/\/[^\s"<>]+/g, '[URL]');
}

async function requestJson(url, headers = {}) {
    const response = await fetch(url, {
        headers: { Accept: 'application/json', ...headers },
        signal: AbortSignal.timeout(20000),
    });
    if (!response.ok) throw new Error(`Douyin returned HTTP ${response.status}.`);
    try {
        return await response.json();
    } catch {
        throw new Error('Douyin did not return the expected public player data.');
    }
}

function playbackUrls(addresses) {
    const urls = new Set();
    for (const address of addresses) {
        const list = address?.url_list;
        const entries = Array.isArray(list) ? list : [list?.main_url, list?.backup_url, list?.fallback_url];
        for (const value of entries) {
            if (typeof value !== 'string') continue;
            try {
                const url = new URL(value);
                if (url.protocol !== 'https:' || url.username || url.password) continue;
                urls.add(value);
            } catch {
                // A malformed URL cannot be passed to the downloader.
            }
        }
    }
    return [...urls];
}

async function getPublicDouyinVideo(id, referer) {
    const iframe = await requestJson(
        `https://open.douyin.com/api/douyin/v1/video/get_iframe_by_video?video_id=${id}`,
    );
    const iframeUrl = iframe.data?.iframe_code?.match(/https:\/\/open\.douyin\.com\/player\/video\?[^"'\s<>]+/i)?.[0];
    if (iframe.err_no !== 0 || !iframeUrl || new URL(iframeUrl).searchParams.get('vid') !== id) {
        throw new Error('Douyin did not confirm a public embedded player for this clip.');
    }

    const detailUrl = new URL('https://www.douyin.com/aweme/v1/web/aweme/detail/');
    detailUrl.search = new URLSearchParams({ aweme_id: id, aid: '6383' });
    const data = await requestJson(detailUrl, {
        Origin: 'https://open.douyin.com',
        Referer: referer,
    });
    const clip = data.aweme_detail;
    const video = clip?.video;
    const duration = Number(video?.duration) / 1000;
    if (data.status_code !== 0 || String(clip?.aweme_id) !== id || !(duration > 0)) {
        throw new Error('The public player did not return a matching video and duration.');
    }

    // Prefer the H.264 playback offered by the public player. Ordinary bitrate
    // alternatives are useful when its default stream contains only picture.
    const alternatives = (video.bit_rate ?? [])
        .filter(rate => !String(rate.gear_name ?? '').startsWith('pay_') && rate.format === 'mp4')
        .sort((first, second) => {
            const resolution = rate => Math.min(rate.play_addr?.width ?? 0, rate.play_addr?.height ?? 0, 1080);
            return resolution(second) - resolution(first) || (second.bit_rate ?? 0) - (first.bit_rate ?? 0);
        });
    const videoUrls = playbackUrls([video.play_addr_h264, video.play_addr, ...alternatives.map(rate => rate.play_addr)]);
    const audioUrls = playbackUrls([
        video.audio?.play_addr,
        video.audio,
        ...(video.bit_rate_audio ?? []).map(rate => rate.audio_meta),
    ]);
    return { duration, videoUrls, audioUrls, referer };
}

async function requestHtml(url, referer) {
    const response = await fetch(url, {
        headers: { Accept: 'text/html', ...(referer ? { Referer: referer } : {}) },
        signal: AbortSignal.timeout(20000),
    });
    if (!response.ok || !response.headers.get('content-type')?.includes('text/html')) {
        throw new Error(`ViralHog did not return a public player page (HTTP ${response.status}).`);
    }
    return response.text();
}

function htmlAttribute(tag, name) {
    return tag.match(new RegExp(`(?:^|\\s)${name}\\s*=\\s*["']([^"']*)["']`, 'i'))?.[1]
        .replace(/&amp;|&#38;|&#x26;/gi, '&');
}

function viralHogPageUrl(value, base) {
    if (!value) return null;
    try {
        const url = new URL(value, base);
        if (url.protocol === 'https:' && !url.username && !url.password &&
            (url.hostname === 'viralhog.com' || url.hostname.endsWith('.viralhog.com'))) return url;
    } catch {
        // Ignore invalid or unrelated source attributes.
    }
    return null;
}

function viralHogVideoUrls(html, page) {
    const urls = new Set();
    for (const video of html.matchAll(/<video\b[^>]*>[\s\S]*?<\/video\s*>/gi)) {
        const tags = video[0].match(/<(?:video|source)\b[^>]*>/gi) ?? [];
        for (const tag of tags) {
            const type = htmlAttribute(tag, 'type');
            if (type && !/^video\/(mp4|quicktime)(?:;|$)/i.test(type)) continue;
            const url = viralHogPageUrl(htmlAttribute(tag, 'src'), page);
            if (url) urls.add(url.href);
        }
    }
    return [...urls];
}

async function getPublicViralHogVideo(id) {
    const watch = `https://viralhog.com/watch/file/${id}`;
    const html = await requestHtml(watch);
    // Use the player embedded by the public watch page, never an account download URL.
    const player = (html.match(/<iframe\b[^>]*>/gi) ?? [])
        .map(tag => viralHogPageUrl(htmlAttribute(tag, 'src'), watch))
        .find(url => url && ['viralhog.com', 'www.viralhog.com'].includes(url.hostname) && /^\/e\/[a-z0-9]+\/?$/i.test(url.pathname));
    if (player) {
        const videoUrls = viralHogVideoUrls(await requestHtml(player.href, watch), player.href);
        if (videoUrls.length) return { duration: null, videoUrls, audioUrls: [], referer: player.href };
    }
    const videoUrls = viralHogVideoUrls(html, watch);
    if (!videoUrls.length) throw new Error('ViralHog did not offer an MP4 in its public playback page.');
    return { duration: null, videoUrls, audioUrls: [], referer: watch };
}

function probe(source, referer) {
    const args = ['-v', 'quiet'];
    if (referer) args.push('-rw_timeout', '7000000', '-referer', referer);
    args.push('-show_entries', 'format=duration:format_tags=major_brand:stream=codec_type,codec_name,width,height', '-of', 'json', source);
    const result = spawnSync('ffprobe', args, { encoding: 'utf8', windowsHide: true, timeout: referer ? 18000 : 60000 });
    if (result.error?.code === 'ENOENT') throw new Error('ffprobe is required and must be available on PATH.');
    if (result.status !== 0) return null;
    try {
        const info = JSON.parse(result.stdout);
        return {
            duration: Number(info.format?.duration),
            brand: info.format?.tags?.major_brand?.trim(),
            video: info.streams?.find(stream => stream.codec_type === 'video'),
            audio: info.streams?.find(stream => stream.codec_type === 'audio'),
        };
    } catch {
        return null;
    }
}

function matchesDuration(media, expected) {
    return media?.duration > 0 && (expected === null || Math.abs(media.duration - expected) <= 2);
}

async function existingVideo(output) {
    if (!await stat(output).then(() => true, error => {
        if (error.code === 'ENOENT') return false;
        throw error;
    })) return false;
    const info = probe(output);
    if (!info?.video || !info.audio || !(info.duration > 0)) {
        throw new Error(`The existing file could not be verified with picture and audio: ${output}`);
    }
    console.log(`Already downloaded and verified: ${output} (${info.duration.toFixed(2)} seconds)`);
    return true;
}

function selectStreams(metadata, referer, rejected) {
    let videoOnly;
    // Bound remote probing, while allowing mirrors and normal quality alternatives.
    for (const url of metadata.videoUrls.filter(url => !rejected.has(url)).slice(0, 12)) {
        const media = probe(url, referer);
        if (!media?.video || !matchesDuration(media, metadata.duration)) continue;
        if (media.audio) return { video: url, info: media };
        videoOnly ??= { video: url, info: media };
    }
    if (videoOnly) {
        for (const url of metadata.audioUrls.filter(url => !rejected.has(url)).slice(0, 6)) {
            const media = probe(url, referer);
            if (media?.audio && !media.video && matchesDuration(media, metadata.duration) &&
                matchesDuration(media, videoOnly.info.duration)) {
                return { ...videoOnly, audio: url };
            }
        }
    }
    throw new Error('No complete public video with matching picture and audio was found.');
}

async function download(mdm, url, output, referer, connections, label) {
    console.log(`Downloading verified ${label} with MDM CLI (${connections} connections).`);
    const child = spawn(mdm, [
        'get', '--direct', '--json', '-o', output, '-c', String(connections),
        '-H', `Referer: ${referer}`, url,
    ], { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
    let errorText = '';
    let lastUpdate = 0;
    const lines = createInterface({ input: child.stdout });
    lines.on('line', line => {
        let event;
        try { event = JSON.parse(line); } catch { return; }
        if (event.error) errorText = safeMessage(event.error);
        if (event.event === 'progress' && Date.now() - lastUpdate >= 10000) {
            lastUpdate = Date.now();
            if (Number.isFinite(event.downloaded)) {
                console.log(`${label}: ${(event.downloaded / 1048576).toFixed(1)} MiB downloaded`);
            }
        }
    });
    child.stderr.on('data', chunk => {
        errorText = safeMessage(errorText + String(chunk)).slice(-400);
    });
    const status = await new Promise((resolveStatus, reject) => {
        child.once('error', reject);
        child.once('close', resolveStatus);
    });
    if (status !== 0) throw new Error(`MDM ${label} failed (exit ${status}): ${errorText || 'see download state'}`);
}

function mergeTracks(video, audio, output, codec) {
    const result = spawnSync('ffmpeg', [
        '-v', 'error', '-nostdin', '-n', '-i', video, '-i', audio,
        '-map', '0:v:0', '-map', '1:a:0', '-c:v', 'copy', '-c:a', codec === 'aac' ? 'copy' : 'aac',
        '-movflags', '+faststart', output,
    ], { encoding: 'utf8', windowsHide: true });
    if (result.error?.code === 'ENOENT') throw new Error('ffmpeg is required to merge separate source tracks.');
    if (result.status !== 0) throw new Error('FFmpeg could not combine the source tracks.');
}

function remuxQuickTime(video, output, audioCodec) {
    const result = spawnSync('ffmpeg', [
        '-v', 'error', '-nostdin', '-n', '-i', video,
        '-map', '0:v:0', '-map', '0:a:0', '-c:v', 'copy', '-c:a', audioCodec === 'aac' ? 'copy' : 'aac',
        '-movflags', '+faststart', '-f', 'mp4', output,
    ], { encoding: 'utf8', windowsHide: true });
    if (result.error?.code === 'ENOENT') throw new Error('ffmpeg is required to remux this QuickTime source.');
    if (result.status !== 0) throw new Error('FFmpeg could not remux the original QuickTime picture and audio into MP4.');
}

async function main() {
    const page = new URL(values.url ?? '');
    const douyinId = ['www.douyin.com', 'douyin.com'].includes(page.hostname) && page.pathname.match(/^\/video\/(\d{16,24})\/?$/)?.[1];
    const viralHogId = ['viralhog.com', 'www.viralhog.com'].includes(page.hostname) && page.pathname.match(/^\/watch\/file\/(\d+)\/?$/)?.[1];
    const id = douyinId || viralHogId;
    if (page.protocol !== 'https:' || !id || page.username || page.password) {
        throw new Error('Provide a full HTTPS Douyin or ViralHog video link.');
    }
    const provider = douyinId ? 'douyin' : 'viralhog';
    const resolveVideo = () => douyinId
        ? getPublicDouyinVideo(id, `https://open.douyin.com/player/video?vid=${id}&autoplay=1`)
        : getPublicViralHogVideo(id);
    if (values.inspect) {
        const metadata = await resolveVideo();
        const plan = selectStreams(metadata, metadata.referer, new Set());
        console.log(JSON.stringify({
            sourceType: provider, id, duration: metadata.duration ?? plan.info.duration,
            width: plan.info.video.width, height: plan.info.video.height,
            hasVideo: true, hasAudio: Boolean(plan.info.audio || plan.audio),
        }));
        return;
    }
    const connections = Number(values.connections);
    if (!values.destination || !values['mdm-cli'] || !Number.isInteger(connections) || connections < 1 || connections > 128) {
        throw new Error('Provide --destination, --mdm-cli and a connection count from 1 to 128.');
    }
    const destination = resolve(values.destination);
    const output = join(destination, `${provider}-${id}.mp4`);
    await mkdir(destination, { recursive: true });
    if (await existingVideo(output)) return;

    const rejected = new Set();
    let lastError;
    for (let attempt = 0; attempt < 3; attempt++) {
        let plan;
        let stage;
        try {
            const metadata = await resolveVideo();
            const referer = metadata.referer;
            plan = selectStreams(metadata, referer, rejected);
            const duration = metadata.duration ?? plan.info.duration;
            console.log(`Public player ${provider} ${id}: ${plan.info.video.width}x${plan.info.video.height}, ${duration.toFixed(2)} seconds, ${plan.audio ? 'separate picture and audio' : 'combined MP4'}.`);
            stage = await mkdtemp(join(destination, `.${provider}-${id}-`));
            const video = join(stage, 'video.mp4');
            const audio = join(stage, 'audio.m4a');
            const merged = join(stage, 'merged.mp4');
            // A fresh public URL and fewer range connections can recover a server-side transfer failure.
            const transferConnections = attempt ? Math.min(connections, 2) : connections;
            await download(values['mdm-cli'], plan.video, video, referer, transferConnections, 'video');
            const downloaded = probe(video);
            if (!downloaded?.video || !matchesDuration(downloaded, duration)) {
                throw new Error('The completed video did not match the full source duration.');
            }
            let result = video;
            if (!downloaded.audio && plan.audio) {
                await download(values['mdm-cli'], plan.audio, audio, referer, transferConnections, 'audio');
                const audioInfo = probe(audio);
                if (!audioInfo?.audio || audioInfo.video || !matchesDuration(audioInfo, downloaded.duration)) {
                    throw new Error('The completed audio did not match the selected video.');
                }
                mergeTracks(video, audio, merged, audioInfo.audio.codec_name);
                result = merged;
                console.log('Combined the original picture and audio tracks.');
            } else if (downloaded.audio && downloaded.brand === 'qt') {
                remuxQuickTime(video, merged, downloaded.audio.codec_name);
                result = merged;
                console.log('Remuxed the original QuickTime video into MP4 without re-encoding the picture.');
            }
            const finished = probe(result);
            if (!finished?.video || !finished.audio || !matchesDuration(finished, duration)) {
                throw new Error('The final MP4 did not contain both picture and audio for the full clip.');
            }
            if (!await existingVideo(output)) {
                await rename(result, output);
                console.log(`Saved: ${output} (${(await stat(output)).size} bytes)`);
            }
            // Only remove files this attempt created, after its final output is verified.
            for (const path of [video, audio, merged]) await rm(path, { force: true });
            await rmdir(stage).catch(() => {});
            return;
        } catch (error) {
            lastError = error;
            if (!plan) throw error;
            rejected.add(plan.video);
            if (plan.audio) rejected.add(plan.audio);
            console.log(`Attempt ${attempt + 1}: ${safeMessage(error.message)}${stage ? ` (transfer files retained at ${stage})` : ''}`);
        }
    }
    throw lastError;
}

main().catch(error => {
    console.error(safeMessage(error.message));
    process.exitCode = 1;
});
