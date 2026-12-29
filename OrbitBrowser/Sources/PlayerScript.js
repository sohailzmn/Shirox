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
    const subtitlesFor = video => Array.from(video.textTracks || []).filter(t => ['subtitles', 'captions'].includes(t.kind));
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
            const subtitles = subtitlesFor(video);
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

    let active = false, current = null, lastReport = -Infinity;
    const playing = video => !video.paused && !video.ended;
    const inPiP = video => video.webkitPresentationMode === 'picture-in-picture' || document.pictureInPictureElement === video;
    const presented = video => video.isConnected && (video.webkitDisplayingFullscreen || inPiP(video) || visible(video));
    const isEpisode = () => !main || /^\/(?:anime|serie)\/(?:stream\/)?[\w%-]+\/staffel-\d+\/episode-\d+\/?$/i.test(location.pathname);
    const feature = video => video && video.duration >= 180 && video.duration <= 14400 && isEpisode();
    const waiting = new WeakSet();
    function supportsPiP(video) {
        if (inPiP(video)) return true;
        if (video.disablePictureInPicture) return false;
        return Boolean((document.pictureInPictureEnabled && video.requestPictureInPicture) ||
            (video.webkitSetPresentationMode && video.webkitSupportsPresentationMode?.('picture-in-picture')));
    }

    // Keep the video in its document so WebKit continues playing and captions,
    // time and the app's overlay all refer to the same media element.
    let expansion = null, armed = null, fit = 'contain';
    const unclipped = {transform: 'none', scale: 'none', translate: 'none', rotate: 'none',
        filter: 'none', 'backdrop-filter': 'none', 'will-change': 'auto', perspective: 'none',
        contain: 'none', 'clip-path': 'none', clip: 'auto', 'mask-image': 'none',
        'transition-property': 'none', 'z-index': '2147483647'};
    function expandElement(element, nonce) {
        const undo = [];
        function style(el, props) {
            for (const [key, next] of Object.entries(props)) {
                const value = el.style.getPropertyValue(key), priority = el.style.getPropertyPriority(key);
                undo.push(() => el.style.setProperty(key, value, priority));
                el.style.setProperty(key, next, 'important');
            }
        }
        for (let ancestor = element.parentElement; ancestor; ancestor = ancestor.parentElement) {
            const root = ancestor === document.documentElement || ancestor === document.body;
            const overflow = root ? 'hidden' : 'visible';
            const props = {...unclipped, 'overflow-x': overflow, 'overflow-y': overflow};
            if (!root && getComputedStyle(ancestor).position === 'static') props.position = 'relative';
            style(ancestor, props);
        }
        style(element, {...unclipped, position: 'fixed', top: '0', left: '0', bottom: 'auto', right: 'auto',
            width: '100%', height: '100%', 'max-width': 'none', 'max-height': 'none',
            'min-width': '0', 'min-height': '0', 'box-sizing': 'border-box', 'object-fit': fit,
            'object-position': 'center', 'background-color': 'black', 'border-radius': '0', 'touch-action': 'none'});
        if (element === current) {
            const controls = element.controls;
            element.playsInline = true;
            element.controls = false;
            undo.push(() => { element.controls = controls; });
        }
        const viewport = window.visualViewport;
        if (viewport) {
            const resize = () => {
                if (!viewport.width || !viewport.height) return;
                for (const [key, n] of Object.entries({width: viewport.width, height: viewport.height,
                    left: viewport.offsetLeft, top: viewport.offsetTop})) element.style.setProperty(key, n + 'px', 'important');
            };
            resize();
            for (const event of ['resize', 'scroll']) {
                viewport.addEventListener(event, resize);
                undo.push(() => viewport.removeEventListener(event, resize));
            }
        }
        expansion = {element, nonce, undo};
        armed = null;
        relay(true, nonce);
    }

    // Each parent can resize its own iframe only. A single-use nonce, supplied
    // by Swift in the isolated world, expires if no selected child responds.
    function relay(expanded, nonce) {
        if (!main && nonce) window.parent.postMessage({orbitFullscreen: 1, expanded, nonce}, '*');
    }
    function collapse(lost = false) {
        if (!expansion) return;
        const {undo, nonce} = expansion;
        expansion = null;
        fit = 'contain';
        for (const restore of undo.reverse()) restore();
        relay(false, nonce);
        if (lost) bridge.postMessage({type: 'fullscreen', expanded: false});
    }
    function armFullscreen(nonce) {
        if (nonce === false) { armed = null; collapse(); return true; }
        if (!active || !isEpisode() || typeof nonce !== 'string' || !/^[\w-]{8,128}$/.test(nonce)) return false;
        armed = {nonce, until: performance.now() + 3000};
        return true;
    }
    const authorized = nonce => armed && armed.nonce === nonce && performance.now() <= armed.until;
    function setExpanded(expanded, nonce) {
        if (expanded === false) { armed = null; collapse(); return true; }
        if (expanded !== true || !feature(current) || !presented(current) || inPiP(current)) return false;
        if (expansion) return expansion.element === current;
        if (!main && !authorized(nonce)) return false;
        expandElement(current, nonce);
        return true;
    }
    function childMessage(event) {
        const data = event.data;
        if (!active || !event.isTrusted || !isEpisode() || !event.source || data?.orbitFullscreen !== 1 ||
            typeof data.expanded !== 'boolean' || !event.origin.startsWith('https://')) return;
        if (data.expanded ? expansion || !authorized(data.nonce) : !expansion || expansion.nonce !== data.nonce) return;
        const frame = Array.from(document.querySelectorAll('iframe')).find(el => el.contentWindow === event.source);
        if (!frame) return;
        if (data.expanded && visible(frame)) expandElement(frame, data.nonce);
        else if (!data.expanded && expansion?.element === frame) collapse();
    }

    // Fullscreen is an app state. Never request the system fullscreen player.
    function requestFullscreen(expanded) {
        if (!feature(current) || !presented(current) || inPiP(current)) return false;
        bridge.postMessage({type: 'fullscreen', expanded});
        return true;
    }
    let lastNative = -Infinity, lastGesture = -Infinity;
    function nativeFullscreen(video, event) {
        if (!event.isTrusted || video !== current || !feature(video) || inPiP(video) ||
            !(video.webkitDisplayingFullscreen || video.webkitPresentationMode === 'fullscreen') ||
            performance.now() - lastNative < 750) return;
        lastNative = performance.now();
        try {
            if (video.webkitExitFullscreen) video.webkitExitFullscreen();
            else video.webkitSetPresentationMode?.('inline');
        } catch { return; }
        if (!expansion) requestFullscreen(true);
    }
    function fullscreenGesture(event) {
        if (!event.isTrusted || !feature(current) || inPiP(current)) return;
        const target = event.target;
        const container = current.closest('.plyr,.video-js,.jwplayer,.mejs__container,.mejs-container,[data-player]') || current.parentElement;
        if (target !== current && !container?.contains(target)) return;
        if (event.type === 'dblclick') {
            if (target !== current && !target.closest?.('.plyr__video-wrapper,.jw-media,.vjs-tech,.mejs__mediaelement')) return;
        } else {
            const button = target.closest?.('[data-plyr="fullscreen"],.vjs-fullscreen-control,.jw-icon-fullscreen,' +
                '.mejs__fullscreen-button,.mejs-fullscreen-button,.fullscreen-button,.fullscreen-toggle,' +
                '[data-action="fullscreen"],[data-fullscreen-toggle],button,[role="button"],[aria-label],[title]');
            if (!button || !container?.contains(button)) return;
            const label = ['aria-label', 'title', 'data-action', 'data-plyr', 'class', 'id']
                .map(key => button.getAttribute(key) || '').join(' ') + ' ' + clean(button.innerText);
            if (!/vollbild|full[\s_-]?screen/i.test(label) && !button.hasAttribute('data-fullscreen-toggle')) return;
        }
        if (!presented(current)) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        if (performance.now() - lastGesture < 400) return;
        lastGesture = performance.now();
        requestFullscreen(!expansion);
    }
    let nativeButtonStyle = null;
    function hideFullscreenButton(video) {
        if (!nativeButtonStyle) {
            nativeButtonStyle = document.createElement('style');
            nativeButtonStyle.textContent = 'video[data-orbit-inline]::-webkit-media-controls-fullscreen-button{display:none!important}';
            (document.head || document.documentElement).appendChild(nativeButtonStyle);
        }
        if (!video.hasAttribute('data-orbit-inline')) video.setAttribute('data-orbit-inline', '');
    }
    function release() {
        if (expansion?.element === current) collapse(true);
        current?.removeAttribute('data-orbit-inline');
        current = null;
        fit = 'contain';
    }
    function report(video, force = false) {
        if (!active) return;
        if (!feature(video) || !Number.isFinite(video.currentTime)) {
            if (video === current) release();
            return;
        }
        if (!force && performance.now() - lastReport < (expansion ? 420 : 1000)) return;
        const shown = presented(video);
        if (video !== current) {
            if (!shown || !playing(video) || (current && playing(current) && presented(current))) return;
            if (current) release();
            current = video;
            hideFullscreenButton(video);
        }
        lastReport = performance.now();
        const audio = shown ? selectTracks(video) : '';
        const subtitles = subtitlesFor(video);
        bridge.postMessage({type: 'video', currentTime: video.currentTime, duration: video.duration,
            playing: playing(video) && shown, visible: Boolean(shown), ended: video.ended,
            rate: video.playbackRate || 1, muted: Boolean(video.muted),
            buffering: playing(video) && (waiting.has(video) || video.readyState < 3),
            pip: inPiP(video), canPiP: supportsPiP(video), captions: subtitles.some(t => t.mode === 'showing'),
            hasCaptions: subtitles.length > 0,
            title: title(), segments: segments(video), language: audio});
        if (!shown) release();
    }

    const observed = new WeakSet();
    function discover() {
        if (expansion && !expansion.element.isConnected) collapse(true);
        if (current && !current.isConnected) report(current, true);
        for (const video of document.querySelectorAll('video')) {
            if (observed.has(video)) continue;
            observed.add(video);
            video.playsInline = true;
            video.addEventListener('timeupdate', () => report(video));
            for (const event of ['playing', 'pause', 'waiting', 'canplay', 'ended', 'seeked', 'durationchange',
                'volumechange', 'ratechange', 'webkitpresentationmodechanged',
                'enterpictureinpicture', 'leavepictureinpicture', 'webkitbeginfullscreen', 'webkitendfullscreen']) {
                video.addEventListener(event, e => {
                    if (event === 'waiting') waiting.add(video);
                    if (['playing', 'canplay', 'pause', 'ended'].includes(event)) waiting.delete(video);
                    report(video, true);
                    if (event === 'webkitbeginfullscreen' || event === 'webkitpresentationmodechanged') nativeFullscreen(video, e);
                });
            }
            video.addEventListener('emptied', () => {
                if (video === current) release();
                waiting.delete(video);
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
        const relevant = 'video,iframe,a[href],h1,title';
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
        window.addEventListener('message', childMessage);
        for (const type of ['click', 'dblclick', 'touchend']) {
            window.addEventListener(type, fullscreenGesture, {capture: true, passive: false});
        }
        window.addEventListener('pageshow', event => {
            if (!event.persisted) return;
            if (main) snapshot();
            else bridge.postMessage({type: 'ready'});
        });
        window.addEventListener('pagehide', () => { if (current) report(current, true); armed = null; collapse(true); });
        return true;
    }

    globalThis.orbitPlayer = Object.freeze({
        activate, snapshot, armFullscreen, setExpanded,
        isExpanded() { return Boolean(expansion?.element?.isConnected); },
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
        enterFullscreen() { return requestFullscreen(true); },
        setRate(rate) {
            if (!current?.isConnected || !Number.isFinite(rate) || rate < 0.5 || rate > 2) return false;
            try { current.playbackRate = rate; report(current, true); return true; } catch { return false; }
        },
        setMuted(muted) {
            if (!current?.isConnected || typeof muted !== 'boolean') return false;
            current.muted = muted;
            report(current, true);
            return true;
        },
        setFit(value) {
            if (!current?.isConnected || !['contain', 'cover'].includes(value)) return false;
            fit = value;
            if (expansion?.element === current) current.style.setProperty('object-fit', fit, 'important');
            return true;
        },
        setCaptions(enabled) {
            if (!current?.isConnected || typeof enabled !== 'boolean') return false;
            const subtitles = subtitlesFor(current);
            if (!subtitles.length) return false;
            captionsChosen.add(current);
            const audio = language(Array.from(current.audioTracks || []).find(t => t.enabled));
            const choice = subtitles.find(t => t.mode === 'showing') || subtitles.find(t => language(t) === 'de') ||
                subtitles.find(t => audio && language(t) === audio) || subtitles.find(t => language(t) === 'en') || subtitles[0];
            for (const track of subtitles) {
                if (enabled && track === choice) track.mode = 'showing';
                else if (track.mode === 'showing') track.mode = 'disabled';
            }
            report(current, true);
            return true;
        },
        togglePiP() {
            const video = current;
            if (!video?.isConnected || !supportsPiP(video)) return false;
            try {
                if (video.webkitSetPresentationMode && (inPiP(video) || video.webkitSupportsPresentationMode?.('picture-in-picture'))) {
                    video.webkitSetPresentationMode(inPiP(video) ? 'inline' : 'picture-in-picture');
                } else if (document.pictureInPictureElement === video) document.exitPictureInPicture().catch(() => report(video, true));
                else if (video.requestPictureInPicture) video.requestPictureInPicture().catch(() => report(video, true));
                else return false;
                return true;
            } catch { return false; }
        }
    });
    if (main) activate();
    else bridge.postMessage({type: 'ready'});
})();
