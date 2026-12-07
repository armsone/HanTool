(() => {
    const store = 'https://smartstore.naver.com/hantongbox';
    const slides = [
        { name: '배달전용 보온식판', href: store, image: photoSrc },
        { name: '영중소 패키지 111', price: '402,000원', unit: '보온용기 · 식판 · 뚜껑 · 쟁반', href: store + '/products/11618832802', image: packagePhoto },
        { name: '한통뚝배기', price: '176,000원', unit: '20세트 × 5박스', href: store + '/products/13740288405', image: potPhoto },
        { name: '회색 보온용기', price: '218,000원', unit: '1박스 20개', href: store + '/products/11609525958', image: greyPhoto }
    ];
    const photo = banner.querySelector('img#hanbraLoungePromoPhotoMain');
    const seller = document.createElement('span');
    seller.className = 'promo-seller';
    seller.textContent = '한통스토어';
    subtitle.before(seller);
    const unitLine = document.createElement('span');
    unitLine.className = 'promo-unit';
    subtitle.after(unitLine);
    const priceLine = document.createElement('span');
    priceLine.className = 'promo-price';
    const rightGroup = document.createElement('div');
    rightGroup.className = 'promo-right';
    const cta = ctaText.parentElement;
    if (cta) {
        cta.before(rightGroup);
        rightGroup.append(priceLine, cta);
    } else {
        rightGroup.append(priceLine);
        banner.append(rightGroup);
    }
    if (photo) photo.parentElement.appendChild(logoWrap);
    const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
    let order = [];
    let current;
    let timer;
    let overlay;

    // Each shuffled deck includes every slide once, including at the first visit.
    function nextSlide() {
        if (!order.length) {
            order = slides.slice();
            for (let i = order.length - 1; i > 0; i--) {
                const j = Math.floor(Math.random() * (i + 1));
                [order[i], order[j]] = [order[j], order[i]];
            }
            const last = order.length - 1;
            if (order[last] === current) {
                const j = Math.floor(Math.random() * last);
                [order[last], order[j]] = [order[j], order[last]];
            }
        }
        return order.pop();
    }

    function show(slide) {
        current = slide;
        const isStore = slide.href === store;
        const unitText = isStore ? '' : (slide.unit || '');
        const priceText = isStore ? '' : (slide.price || '');
        const priceSummary = [priceText, unitText].filter(Boolean).join(' · ');
        banner.href = slide.href;
        banner.classList.toggle('promo-has-price', Boolean(priceText));
        subtitle.textContent = slide.name;
        unitLine.textContent = unitText;
        unitLine.hidden = !unitText;
        priceLine.textContent = priceText;
        priceLine.hidden = !priceText;
        ctaText.textContent = isStore ? '스토어 보기' : '상품 보기';
        banner.dataset.hanbraTitle = '한통도시락 · ' + slide.name;
        banner.setAttribute('aria-label', [banner.dataset.hanbraTitle, priceSummary, ctaText.textContent].filter(Boolean).join(' '));
        if (photo) {
            photo.src = slide.image;
            photo.style.background = slide.image === greyPhoto ? '#d9d9d9' : '#fffbf2';
        }
    }

    // Reuse the live card's rules for inert half-panel copies, including night mode.
    const sheet = document.createElement('style');
    // Define the photo inset once for the live card and both flip faces.
    style.textContent += `
        #hanbraLoungePromoBanner {
            --promo-inset:8px; --promo-radius:14px; --promo-photo-width:76px; --promo-border:1px;
            display:grid; grid-template-columns:var(--promo-photo-width) minmax(0,1fr) auto; grid-template-rows:minmax(0,1fr);
            height:94px; gap:0 12px; align-items:center; box-sizing:border-box;
            padding:var(--promo-inset); border-width:var(--promo-border); border-radius:var(--promo-radius);
        }
        #hanbraLoungePromoPhoto {
            position:relative; width:100%; height:var(--promo-photo-width); aspect-ratio:auto; align-self:center; justify-self:start;
            border-radius:max(0px, calc(var(--promo-radius) - var(--promo-border) - var(--promo-inset)));
        }
        #hanbraLoungePromoPhotoMain { width:100%; height:100%; object-fit:contain; border-radius:inherit; }
        #hanbraLoungePromoBody {
            justify-self:start; text-align:start; display:flex; flex-direction:column;
            align-items:flex-start; justify-content:center; gap:2px; min-width:0;
        }
        #hanbraLoungePromoPhoto::before {
            content:''; position:absolute; pointer-events:none; inset:0 auto auto 0; width:46px; height:22px;
            background:radial-gradient(ellipse at top left,rgba(255,251,242,.97) 35%,rgba(255,251,242,.85) 55%,transparent 86%);
        }
        #hanbraLoungePromoBanner #hanbraLoungePromoLogoWrap {
            position:absolute; top:3px; left:3px; width:32px; height:12px;
            display:block; overflow:hidden; padding:0; border:0; border-radius:0; background:transparent; pointer-events:none;
        }
        #hanbraLoungePromoBanner #hanbraLoungePromoLogo {
            position:absolute; left:-1.49px; top:-1.07px; width:34.99px; height:13.65px; max-width:none;
        }
        #hanbraLoungePromoBody .promo-seller {
            display:block; margin:0; color:var(--muted,var(--ink)); font-size:11.5px; line-height:1.25; font-weight:400; letter-spacing:-.01em;
        }
        #hanbraLoungePromoSubtitle { margin:0; color:var(--ink,inherit); font-size:15px; line-height:1.3; font-weight:400; letter-spacing:-.015em; }
        .promo-unit {
            color:var(--muted,var(--ink)); font-size:12px; line-height:1.3; font-weight:400; font-variant-numeric:tabular-nums;
        }
        .promo-right {
            display:flex; flex-direction:column; align-items:flex-end; justify-content:center; gap:3px;
            text-align:end; justify-self:end;
        }
        .promo-price {
            color:var(--ink,inherit); font-size:16px; line-height:1.2; font-weight:400;
            font-variant-numeric:tabular-nums; letter-spacing:-.015em; white-space:nowrap;
        }
        .promo-price[hidden], .promo-unit[hidden] { display:none; }
        #hanbraLoungePromoCta { margin:0; color:var(--muted,var(--ink)); font-size:11.5px; line-height:1.25; font-weight:400; white-space:nowrap; }
        @media (max-width:480px) {
            #hanbraLoungePromoBanner { grid-template-rows:auto auto; row-gap:2px; }
            #hanbraLoungePromoPhoto { grid-column:1; grid-row:1 / 3; }
            #hanbraLoungePromoBody { grid-column:2; grid-row:1 / 3; align-self:center; gap:1px; }
            #hanbraLoungePromoBanner.promo-has-price #hanbraLoungePromoBody { grid-row:1; align-self:end; }
            #hanbraLoungePromoBody .promo-seller { display:none; }
            #hanbraLoungePromoSubtitle { font-size:14px; line-height:1.25; }
            .promo-unit { font-size:11px; line-height:1.2; }
            .promo-right { display:contents; }
            .promo-price { grid-column:2; grid-row:2; align-self:start; justify-self:start; font-size:15px; line-height:1.25; }
            #hanbraLoungePromoCta { grid-column:3; grid-row:1 / 3; align-self:center; justify-self:end; }
            #hanbraLoungePromoCta > span { display:none; }
        }`;
    sheet.textContent = style.textContent.replace(/#(hanbraLoungePromo\w+)/g, '.flap-$1') + `
        #hanbraLoungePromoBanner { position: relative; }
        .promo-flip { position:absolute; inset:0; overflow:hidden; pointer-events:none; perspective:700px; }
        .promo-half { position:absolute; left:0; width:100%; height:50%; overflow:hidden;
            background:var(--card); backface-visibility:hidden; }
        .promo-half.upper { top:0; transform-origin:bottom; }
        .promo-half.lower { bottom:0; transform-origin:top; }
        .promo-half > .flap-hanbraLoungePromoBanner { position:absolute; margin:0; left:0;
            width:100%; height:200%; min-height:0; box-sizing:border-box; border:0; border-radius:0; }
        .promo-half.upper > div { top:0; } .promo-half.lower > div { bottom:0; }`;
    document.head.append(sheet);

    function copyFace() {
        const face = document.createElement('div');
        face.className = 'flap-' + banner.id;
        if (banner.classList.contains('promo-has-price')) face.classList.add('promo-has-price');
        for (const child of banner.children) face.append(child.cloneNode(true));
        for (const el of face.querySelectorAll('[id]')) {
            el.classList.add('flap-' + el.id);
            el.removeAttribute('id');
        }
        return face;
    }

    function finishFlip() {
        overlay?.remove();
        overlay = null;
    }

    function flip() {
        finishFlip();
        const before = copyFace();
        show(nextSlide());
        if (reducedMotion.matches) return;
        overlay = document.createElement('span');
        overlay.className = 'promo-flip';
        overlay.setAttribute('aria-hidden', 'true');
        function half(face, side) {
            const part = document.createElement('span');
            part.className = 'promo-half ' + side;
            part.append(face);
            overlay.append(part);
            return part;
        }
        half(before.cloneNode(true), 'lower');
        const outgoing = half(before, 'upper');
        const incoming = half(copyFace(), 'lower');
        banner.append(overlay);
        outgoing.animate([{transform:'rotateX(0deg)'}, {transform:'rotateX(-90deg)'}],
            {duration:220, easing:'ease-in', fill:'forwards'});
        const landing = incoming.animate([{transform:'rotateX(90deg)'}, {transform:'rotateX(0deg)'}],
            {duration:220, delay:220, easing:'ease-out', fill:'both'});
        landing.onfinish = finishFlip;
    }

    function schedule() {
        clearTimeout(timer);
        if (!banner.isConnected || document.hidden || banner.matches(':hover, :focus-within')) return;
        timer = setTimeout(() => {
            if (!banner.isConnected || document.hidden || banner.matches(':hover, :focus-within')) return;
            flip();
            schedule();
        }, 10000);
    }

    show(nextSlide());
    for (const event of ['pointerenter', 'focusin', 'pointerdown']) {
        banner.addEventListener(event, () => { clearTimeout(timer); finishFlip(); });
    }
    for (const event of ['pointerleave', 'focusout', 'pointerup', 'pointercancel']) {
        banner.addEventListener(event, () => queueMicrotask(schedule));
    }
    document.addEventListener('visibilitychange', schedule);
    window.addEventListener('pageshow', schedule);
    window.addEventListener('pagehide', () => clearTimeout(timer));
    schedule();
})();
