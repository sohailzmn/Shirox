// Installed in the app's isolated content world. Each frame only handles its own DOM.
(() => {
    'use strict';
    const bridge = window.webkit?.messageHandlers?.orbit;
    if (!bridge || globalThis.orbitPlayer) return;
    const main = window === window.top;
    function section(url) {
        if (url.protocol !== 'https:' || url.port || url.username || url.password) return null;
        const host = url.hostname.toLowerCase().replace(/^www\./, '');
        if (['aniworld.to', 'aniworld.cc'].includes(host)) return 'anime';
        if (['s.to', 'serienstream.to', 'serienstream.cx'].includes(host)) return 'serie';
        return null;
    }
    if (main && !section(location)) return;

    const clean = text => String(text || '').replace(/\s+/g, ' ').trim().slice(0, 160);
    const title = () => main ? clean(document.querySelector('h1')?.innerText || document.title) : '';
    function visible(el) {
        if (!el.isConnected || !el.getClientRects().length || el.closest('[hidden],[aria-hidden="true"]')) return false;
        const bounds = el.getBoundingClientRect();
        if (bounds.width <= 0 || bounds.height <= 0) return false;
        const style = getComputedStyle(el);
        return style.visibility === 'visible' && Number(style.opacity) > 0;
    }

    // Only send links the page actually presents for this show. Swift verifies
    // the site, season and ordering again before offering another episode.
    let lastPage = '';
    function sendPage() {
        if (!main) return;
        const route = /^\/(anime|serie)\/(?:stream\/)?([\w%-]+)(?:\/|$)/i;
        const show = location.pathname.match(route);
        const links = [], seen = new Set(), mal = new Set();
        if (show && show[1] === section(location)) {
            for (const anchor of document.querySelectorAll('a[href]')) {
                let url;
                try { url = new URL(anchor.href); } catch { continue; }
                if (show[1] === 'anime' && url.protocol === 'https:' && !url.username && !url.password && !url.port &&
                    /^(?:www\.)?myanimelist\.net$/i.test(url.hostname)) {
                    const match = url.pathname.match(/^\/anime\/([1-9]\d{0,8})(?:\/|$)/);
                    if (match && visible(anchor)) mal.add(Number(match[1]));
                    continue;
                }
                if (links.length >= 500 || section(url) !== show[1] || url.href.length > 512) continue;
                url.hash = '';
                if (!/^\?lang=[a-z0-9-]{1,12}$/i.test(url.search)) url.search = '';
                if (seen.has(url.href)) continue;
                const match = url.pathname.match(route);
                if (!match || match[1] !== show[1] || match[2] !== show[2] ||
                    !/^\/(?:anime|serie)\/(?:stream\/)?[\w%-]+\/staffel-\d{1,6}\/episode-\d{1,6}\/?$/i.test(url.pathname) ||
                    !visible(anchor) || anchor.closest('[aria-disabled="true"],[inert]')) continue;
                seen.add(url.href);
                links.push({href: url.href, label: clean(anchor.innerText || anchor.title || anchor.getAttribute('aria-label')),
                    rel: clean(anchor.rel).toLowerCase()});
            }
        }
        const message = {type: 'page', title: title(), links};
        if (mal.size === 1) message.malID = mal.values().next().value;
        const key = location.pathname + JSON.stringify(message);
        if (key !== lastPage) { lastPage = key; bridge.postMessage(message); }
    }

    function language(track) {
        if (!track) return '';
        const tag = clean(track.language).toLowerCase().split(/[-_]/)[0];
        if (['de', 'deu', 'ger'].includes(tag)) return 'de';
        if (['en', 'eng'].includes(tag)) return 'en';
        if (tag && tag !== 'und') return /^[a-z]{2,3}$/.test(tag) ? tag : '';
        const label = clean(track.label);
        if (/^(de|ger|deu|deutsch|german)\b/i.test(label)) return 'de';
        if (/^(en|eng|english|englisch)\b/i.test(label)) return 'en';
        return '';
    }

    // Make each initial choice once. A later manual change belongs to the viewer.
    const audioChosen = new WeakSet(), captionsChosen = new WeakSet();
    function selectTracks(video) {
        const tracks = Array.from(video.audioTracks || []);
        if (tracks.length && !audioChosen.has(video)) {
            const choice = tracks.find(t => language(t) === 'de') || tracks.find(t => language(t) === 'en');
            if (choice) {
                audioChosen.add(video);
                for (const track of tracks) if (track.enabled !== (track === choice)) track.enabled = track === choice;
            }
        }
        const active = language(tracks.find(t => t.enabled));
        if (active && active !== 'de' && !captionsChosen.has(video)) {
            const subtitles = Array.from(video.textTracks || []).filter(t => ['subtitles', 'captions'].includes(t.kind));
            const german = subtitles.find(t => language(t) === 'de');
            if (subtitles.some(t => t.mode === 'showing')) captionsChosen.add(video);
            else if (german) { captionsChosen.add(video); german.mode = 'showing'; }
        }
        return active;
    }

    // Read declared chapter times, never infer a chapter from dialogue or subtitles.
    function segments(video) {
        const result = [];
        for (const track of Array.from(video.textTracks || [])) {
            if (!['chapters', 'metadata'].includes(track.kind)) continue;
            if (track.kind === 'chapters' && track.mode === 'disabled') track.mode = 'hidden';
            const cues = track.cues;
            for (let i = 0; i < Math.min(cues?.length || 0, 200); i++) {
                const cue = cues[i], start = cue.startTime, end = cue.endTime;
                if (![start, end].every(Number.isFinite) || start < 0 || end <= start ||
                    end > video.duration || end - start > 600) continue;
                let value = cue.value ?? cue.text;
                if (typeof value === 'string' && value.startsWith('{') && value.length < 2048) {
                    try { value = JSON.parse(value); } catch { continue; }
                }
                const text = clean(value?.type || value?.title || value?.label || value);
                let kind;
                if (/^(intro|opening|op|vorspann)\b/i.test(text)) kind = 'intro';
                else if (/^(outro|ending|ed|abspann|credits)\b/i.test(text)) kind = 'outro';
                else if (/^(recap|previously|rückblick|rückblende|bisher|zusammenfassung)\b/i.test(text)) kind = 'recap';
                if (kind && !result.some(s => s.kind === kind && s.start === start && s.end === end)) {
                    result.push({kind, start, end});
                    if (result.length === 16) return result;
                }
            }
        }
        return result.sort((a, b) => a.start - b.start);
    }

    let active = false, current = null, lastReport = -Infinity, restore = null;
    const inline = {position: 'fixed', top: '0', right: '0', bottom: '0', left: '0',
        width: '100%', height: '100%', 'max-width': 'none', 'max-height': 'none',
        'object-fit': 'contain', 'background-color': 'black', 'z-index': '2147483647'};
    function setExpanded(expanded) {
        if (!expanded) {
            if (restore) restore();
            restore = null;
            return true;
        }
        const video = current;
        if (!video?.isConnected) return false;
        if (restore) return true;
        const original = Object.keys(inline).map(key =>
            [key, video.style.getPropertyValue(key), video.style.getPropertyPriority(key)]);
        const controls = video.controls;
        for (const [key, value] of Object.entries(inline)) video.style.setProperty(key, value, 'important');
        video.controls = true;
        restore = () => {
            for (const [key, value, priority] of original) video.style.setProperty(key, value, priority);
            video.controls = controls;
        };
        return true;
    }

    const playing = video => !video.paused && !video.ended;
    const presented = video => video.isConnected && (video.webkitDisplayingFullscreen ||
        video.webkitPresentationMode === 'picture-in-picture' || document.pictureInPictureElement === video || visible(video));
    function report(video, force = false) {
        if (!active || !Number.isFinite(video.duration) || video.duration < 60 || video.duration > 14400 ||
            !Number.isFinite(video.currentTime)) return;
        if (!force && performance.now() - lastReport < 1000) return;
        const shown = presented(video);
        if (video !== current) {
            if (!shown || !playing(video) || (current && playing(current) && presented(current))) return;
            setExpanded(false);
            current = video;
        }
        lastReport = performance.now();
        const audio = shown ? selectTracks(video) : '';
        bridge.postMessage({type: 'video', currentTime: video.currentTime, duration: video.duration,
            playing: playing(video) && shown, visible: Boolean(shown), ended: video.ended,
            title: title(), segments: segments(video), language: audio});
        if (!shown) { setExpanded(false); current = null; }
    }

    const observed = new WeakSet();
    function discover() {
        if (current && !current.isConnected) report(current, true);
        for (const video of document.querySelectorAll('video')) {
            if (observed.has(video)) continue;
            observed.add(video);
            video.playsInline = true;
            video.addEventListener('timeupdate', () => report(video));
            for (const event of ['playing', 'pause', 'ended', 'seeked', 'durationchange', 'webkitpresentationmodechanged',
                'enterpictureinpicture', 'leavepictureinpicture', 'webkitbeginfullscreen', 'webkitendfullscreen']) {
                video.addEventListener(event, () => report(video, true));
            }
            video.addEventListener('emptied', () => {
                audioChosen.delete(video);
                captionsChosen.delete(video);
            });
            report(video, true);
        }
    }

    function snapshot() {
        if (!active) return false;
        lastPage = '';
        sendPage();
        const previous = current;
        discover();
        if (current && previous === current) report(current, true);
        return true;
    }
    function activate() {
        if (active) return true;
        active = true;
        discover();
        sendPage();
        let timer = null;
        function refresh() {
            if (timer !== null) return;
            timer = setTimeout(() => { timer = null; discover(); sendPage(); }, 250);
        }
        // Avoid rescanning the entire episode list when the player's timer changes.
        const relevant = 'video,a[href],h1,title';
        new MutationObserver(records => {
            for (const change of records) {
                if (change.type === 'attributes' || change.target.closest?.(relevant)) { refresh(); return; }
                for (const nodes of [change.addedNodes, change.removedNodes]) {
                    for (const node of nodes) {
                        if (node.matches?.(relevant) || node.querySelector?.(relevant)) { refresh(); return; }
                    }
                }
            }
        }).observe(document, {subtree: true, childList: true, attributes: true,
            attributeFilter: ['href', 'hidden', 'aria-hidden', 'aria-disabled', 'rel']});
        window.addEventListener('popstate', refresh);
        window.addEventListener('pageshow', event => {
            if (!event.persisted) return;
            if (main) snapshot();
            else bridge.postMessage({type: 'ready'});
        });
        window.addEventListener('pagehide', () => { if (current) report(current, true); setExpanded(false); });
        return true;
    }

    globalThis.orbitPlayer = Object.freeze({
        activate, snapshot, setExpanded,
        seek(seconds) {
            if (!current?.isConnected || !Number.isFinite(current.duration) ||
                !Number.isFinite(seconds) || seconds < 0 || seconds > current.duration) return false;
            try { current.currentTime = seconds; return true; } catch { return false; }
        },
        toggle() {
            const video = current;
            if (!video?.isConnected) return false;
            try {
                if (playing(video)) video.pause();
                else video.play().catch(() => report(video, true));
                return true;
            } catch { return false; }
        },
        enterFullscreen() {
            if (!current?.isConnected) return false;
            try {
                if (current.webkitEnterFullscreen) current.webkitEnterFullscreen();
                else if (current.requestFullscreen) current.requestFullscreen().catch(() => {});
                else return false;
                return true;
            } catch { return false; }
        }
    });
    if (main) activate();
    else bridge.postMessage({type: 'ready'});
})();
