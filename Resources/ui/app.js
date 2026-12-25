(() => {
  'use strict';

  const state = {
    view: 'flash',
    subtab: 'auto',
    paired: [],
    device: { connected: false, connecting: false },
    backups: [],
    prebuilt: [],
    inspected: null,
    autoBuild: null,
    busyBackup: false,
    busyPrepare: false,
    busyArchive: false,
    fota: { state: 'ready', percent: 0 },
    logs: [],
    sppTrace: [],
    sppRawLatest: {},
    busyExportDiag: false,
    logFilter: 'all',
    pendingFlash: null,
    env: {
      patcherAvailable: false,
      backupsDir: '',
      platform: 'macos',
      appVersion: '1.1.0',
      appVersionCode: 110,
      author: 'Tsifrokayf',
      repoUrl: 'https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher',
      donateUrl: 'https://pay.cloudtips.ru/p/d783fec6',
    },
    updateInfo: null,
    checkingUpdates: false,
    buildOptions: {
      codecs: ['ldac', 'aptx_hd', 'aptx'],
      volumeBoostDb: 0.0,
    },
  };

  function postNative(action, payload = {}) {
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.bridge) {
      window.webkit.messageHandlers.bridge.postMessage({ action, ...payload });
    } else if (window.AndroidBridge && typeof window.AndroidBridge.postMessage === 'function') {
      window.AndroidBridge.postMessage(JSON.stringify({ action, ...payload }));
    } else if (location.protocol === 'http:' || location.protocol === 'https:') {
      fetch('/api/action', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action, ...payload }),
      }).catch(() => {});
    }
  }

  const $ = (id) => document.getElementById(id);

  // ---------- Theme Switcher (<meta name="color-scheme"> + theme-color + native appearance) ----------
  const metaScheme = document.querySelector('meta[name="color-scheme"]');
  const metaLight = $('meta-theme-light');
  const metaDark = $('meta-theme-dark');
  function applyTheme(mode, persist = true) {
    if (mode === 'light' || mode === 'dark') {
      metaScheme.content = mode;
      document.documentElement.dataset.theme = mode;
      const col = mode === 'dark' ? '#161719' : '#f5f6f7';
      if (metaLight) metaLight.content = col;
      if (metaDark) metaDark.content = col;
      if (persist) {
        try { localStorage.setItem('buds-flasher-theme', mode); } catch (_) {}
      }
    } else {
      metaScheme.content = 'light dark';
      delete document.documentElement.dataset.theme;
      if (metaLight) metaLight.content = '#f5f6f7';
      if (metaDark) metaDark.content = '#161719';
      if (persist) {
        try { localStorage.removeItem('buds-flasher-theme'); } catch (_) {}
      }
    }
    document.querySelectorAll('.seg-btn[data-theme]').forEach((b) => {
      b.setAttribute('aria-pressed', String(b.dataset.theme === mode));
    });
    postNative('setTheme', { mode });
  }

  (() => {
    const qp = new URLSearchParams(location.search).get('theme');
    if (qp === 'light' || qp === 'dark') {
      applyTheme(qp, false);
      return;
    }
    let saved = 'system';
    try {
      const s = localStorage.getItem('buds-flasher-theme');
      if (s === 'light' || s === 'dark') saved = s;
    } catch (_) {}
    applyTheme(saved, false);
  })();

  document.querySelectorAll('.seg-btn[data-theme]').forEach((btn) => {
    btn.addEventListener('click', () => applyTheme(btn.dataset.theme));
  });

  // ---------- Primary Navigation ----------
  function switchView(view) {
    state.view = view;
    document.querySelectorAll('.nav-btn').forEach((btn) => {
      if (btn.dataset.view === view) {
        btn.setAttribute('aria-current', 'page');
      } else {
        btn.removeAttribute('aria-current');
      }
    });
    ['flash', 'backups', 'diagnostics', 'about'].forEach((v) => {
      $(`view-${v}`).hidden = v !== view;
    });
  }

  document.querySelectorAll('.nav-btn').forEach((btn) => {
    btn.addEventListener('click', () => switchView(btn.dataset.view));
  });

  // ---------- Accessible Mode Tabs ----------
  const modeTabs = [$('tab-auto'), $('tab-custom')];
  function selectSubtab(which) {
    state.subtab = which;
    const isAuto = which === 'auto';
    $('tab-auto').setAttribute('aria-selected', String(isAuto));
    $('tab-auto').tabIndex = isAuto ? 0 : -1;
    $('tab-custom').setAttribute('aria-selected', String(!isAuto));
    $('tab-custom').tabIndex = isAuto ? -1 : 0;
    $('panel-auto').hidden = !isAuto;
    $('panel-custom').hidden = isAuto;
  }

  modeTabs.forEach((tab, idx) => {
    tab.addEventListener('click', () => selectSubtab(idx === 0 ? 'auto' : 'custom'));
    tab.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
        e.preventDefault();
        const next = idx === 0 ? 1 : 0;
        modeTabs[next].focus();
        selectSubtab(next === 0 ? 'auto' : 'custom');
      }
    });
  });

  // ---------- Formatting ----------
  function fmtBytes(n) {
    if (!n || n <= 0) return '0 КБ';
    if (n >= 1048576) return `${(n / 1048576).toFixed(2)} МБ`;
    return `${(n / 1024).toFixed(1)} КБ`;
  }

  function fmtDate(iso) {
    if (!iso) return '-';
    try {
      const d = new Date(iso);
      return d.toLocaleString('ru-RU', { day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' });
    } catch (_) {
      return iso;
    }
  }

  function fmtEta(sec) {
    if (!sec || sec <= 0) return '--';
    const m = Math.floor(sec / 60);
    const s = sec % 60;
    return m > 0 ? `${m} мин ${String(s).padStart(2, '0')} с` : `${s} с`;
  }

  function esc(str) {
    return String(str ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  // ---------- Build Options (Codecs + Hardware DAC Volume Boost) ----------
  const CODEC_LABELS = { ldac: 'LDAC', aptx_hd: 'aptX HD', aptx: 'aptX' };

  function readSelectedCodecs() {
    const out = [];
    if ($('chk-codec-ldac').checked) out.push('ldac');
    if ($('chk-codec-aptx-hd').checked) out.push('aptx_hd');
    if ($('chk-codec-aptx').checked) out.push('aptx');
    return out;
  }

  function formatPresetSummary() {
    const codecs = state.buildOptions.codecs;
    const boost = state.buildOptions.volumeBoostDb;
    const cPart = codecs.length ? codecs.map((c) => CODEC_LABELS[c] || c).join(' + ') : 'Только сток';
    const vPart = boost >= 0.05 ? `DAC +${boost.toFixed(1)} дБ` : 'DAC сток';
    return `${cPart}, ${vPart}`;
  }

  function syncBuildOptionsUI() {
    const codecs = readSelectedCodecs();
    const slider = $('vol-boost-slider');
    const boost = Math.max(0, Math.min(9, Math.round(Number(slider.value || 0) * 2) / 2));
    state.buildOptions.codecs = codecs;
    state.buildOptions.volumeBoostDb = boost;

    slider.style.setProperty('--attr-min', slider.min || '0');
    slider.style.setProperty('--attr-max', slider.max || '9');
    slider.style.setProperty('--control-value', String(boost));

    const out = $('vol-boost-output');
    const hint = $('vol-boost-hint');
    const d = state.device;
    const hasModel = d.connected && d.isLdacSupported && typeof d.stockMaxVolumeDb === 'number';
    const stockMax = hasModel ? d.stockMaxVolumeDb : -2.0;
    const targetMax = Math.min(6.0, stockMax + boost);
    const fmtDb = (v) => `${v >= 0 ? '+' : ''}${v.toFixed(1)}`;

    if (boost < 0.05) {
      out.textContent = 'Сток (+0.0 дБ)';
      out.className = 'vol-readout mono';
      slider.setAttribute('aria-valuetext', 'Сток, без усиления');
      hint.className = 'opt-hint';
      hint.textContent = hasModel
        ? `${d.modelDisplayName}: штатный максимум ${fmtDb(stockMax)} дБ. Работает на всех кодеках.`
        : 'Штатные таблицы громкости без изменений (сток -2.0 дБ на R510, -5..-8 дБ на Buds3/4).';
    } else {
      out.textContent = `+${boost.toFixed(1)} дБ (макс. ${fmtDb(targetMax)} дБ)`;
      slider.setAttribute('aria-valuetext', `Усиление плюс ${boost.toFixed(1)} децибел, максимум ${fmtDb(targetMax)} децибел`);
      if (targetMax > 0.05) {
        out.className = 'vol-readout mono is-warn';
        hint.className = 'opt-hint is-warn';
        const capNote = (stockMax + boost) > 6.01 ? ' (сработает лимит +6.0 дБ)' : '';
        hint.textContent = `${hasModel ? d.modelDisplayName : 'R510'}: ${fmtDb(stockMax)} -> ${fmtDb(targetMax)} дБ${capNote}. Выше 0 дБ на громких треках возможен клиппинг; уровень тишины [0] не тронут.`;
      } else {
        out.className = 'vol-readout mono is-boosted';
        hint.className = 'opt-hint';
        hint.textContent = `${hasModel ? d.modelDisplayName : 'R510'}: ${fmtDb(stockMax)} -> ${fmtDb(targetMax)} дБ, без цифрового клиппинга (уровень тишины [0] сохранён).`;
      }
    }

    const codecsHint = $('codecs-hint');
    if (codecs.length === 0 && boost < 0.05) {
      codecsHint.className = 'opt-hint is-err';
      codecsHint.textContent = 'Выберите хотя бы один кодек или задайте усиление громкости выше 0 дБ.';
    } else if (codecs.length === 0) {
      codecsHint.className = 'opt-hint';
      codecsHint.textContent = 'Режим без новых кодеков: патчатся только аппаратные таблицы громкости DAC.';
    } else {
      codecsHint.className = 'opt-hint';
      codecsHint.textContent = 'Штатные SBC, AAC, SSC и LC3 сохраняются без изменений.';
    }

    const presetLine = $('ins-patch-preset');
    if (presetLine) {
      presetLine.textContent = `Параметры сборки: ${formatPresetSummary()} (задаются во вкладке «Автосборка»).`;
    }

    updatePipelineActions();
  }

  function showToast(kind, message) {
    const stack = $('toast-stack');
    const el = document.createElement('div');
    el.className = 'toast';
    el.dataset.kind = kind || 'info';
    el.textContent = message;
    stack.appendChild(el);
    setTimeout(() => el.remove(), 4600);
  }

  // ---------- Paired Devices & Connection ----------
  function renderPairedDevices() {
    const sel = $('device-select');
    const prev = sel.value;
    sel.innerHTML = '';

    const supported = state.paired.filter((d) => d.isGalaxyBuds && d.isLdacSupported);

    if (!supported.length) {
      const opt = document.createElement('option');
      opt.value = '';
      opt.textContent = 'Поддерживаемые Galaxy Buds не найдены';
      sel.appendChild(opt);
      updateConnectionButtons();
      return;
    }

    supported.forEach((d) => {
      const opt = document.createElement('option');
      opt.value = d.address;
      opt.dataset.name = d.name;
      opt.textContent = `${d.name} (${d.detectedModel})`;
      sel.appendChild(opt);
    });

    if (prev && supported.some((d) => d.address === prev)) {
      sel.value = prev;
    }
    updateConnectionButtons();
  }

  function updateConnectionButtons() {
    const d = state.device;
    const btn = $('btn-connect');
    const sel = $('device-select');
    const flashing = ['initializing', 'uploading', 'verifying'].includes(state.fota.state);

    if (d.connecting) {
      btn.textContent = 'Подключение...';
      btn.disabled = true;
      sel.disabled = true;
    } else if (d.connected) {
      btn.textContent = 'Отключить';
      btn.className = 'btn btn-secondary';
      btn.disabled = flashing;
      sel.disabled = true;
    } else {
      btn.textContent = 'Подключить';
      btn.className = 'btn btn-primary';
      btn.disabled = !sel.value;
      sel.disabled = false;
    }
  }

  function renderDeviceState() {
    const d = state.device;
    const badge = $('rail-conn-badge');
    const badgeTxt = $('rail-conn-text');
    const details = $('rail-device-details');
    const tel = $('telemetry-strip');

    if (d.connecting) {
      badge.dataset.state = 'connecting';
      badgeTxt.textContent = 'Связь...';
    } else if (d.connected) {
      badge.dataset.state = 'online';
      badgeTxt.textContent = 'В сети';
    } else {
      badge.dataset.state = 'offline';
      badgeTxt.textContent = 'Нет связи';
    }

    if (!d.connected) {
      tel.hidden = true;
      details.innerHTML = '<p class="sidebar-hint">Выберите наушники в верхней панели и нажмите «Подключить».</p>';
      $('model-callout').hidden = true;
    } else {
      tel.hidden = false;
      const fmtBatt = (v, ch) => (v < 0 ? '--' : `${v}%${ch ? ' +' : ''}`);
      const bl = $('tel-batt-l');
      const br = $('tel-batt-r');
      const bc = $('tel-batt-c');
      const cp = $('tel-coupled');

      bl.textContent = fmtBatt(d.batteryLeft, d.chargingLeft);
      br.textContent = fmtBatt(d.batteryRight, d.chargingRight);
      bc.textContent = d.batteryCase < 0 ? '--' : fmtBatt(d.batteryCase, d.chargingCase);
      bl.className = `tel-v mono ${d.batteryLeft >= 0 && d.batteryLeft < 20 ? 'is-err' : ''}`;
      br.className = `tel-v mono ${d.batteryRight >= 0 && d.batteryRight < 20 ? 'is-err' : ''}`;

      if (d.batteryLeft >= 0 || d.batteryRight >= 0) {
        cp.textContent = d.isCoupled ? 'Оба активны' : 'Нет связи L+R';
        cp.className = `tel-v ${d.isCoupled ? 'is-ok' : 'is-err'}`;
      } else {
        cp.textContent = 'Ожидание...';
        cp.className = 'tel-v';
      }

      $('tel-sw').textContent = d.swVersion || 'Чтение...';

      details.innerHTML = `
        <dl>
          <div class="rail-kv"><dt>Модель</dt><dd>${esc(d.modelDisplayName || d.name)}</dd></div>
          <div class="rail-kv"><dt>Код</dt><dd class="mono">${esc(d.modelCode)}</dd></div>
          <div class="rail-kv"><dt>SoC</dt><dd class="mono">${esc(d.chipName || '-')}</dd></div>
          <div class="rail-kv"><dt>ПО</dt><dd class="mono">${esc(d.swVersion || '...')}</dd></div>
          ${d.hwVersion ? `<div class="rail-kv"><dt>HW</dt><dd class="mono">${esc(d.hwVersion)}</dd></div>` : ''}
          ${d.serialLeft ? `<div class="rail-kv"><dt>S/N (L)</dt><dd class="mono">${esc(d.serialLeft)}</dd></div>` : ''}
        </dl>
      `;

      const callout = $('model-callout');
      if (!d.isLdacSupported) {
        callout.hidden = false;
        callout.className = 'notice notice-err';
        callout.textContent = `Модель ${d.modelDisplayName} (${d.modelCode}) не поддерживается патчером: неподдерживаемая платформа или подписанный загрузчик.`;
      } else if (!d.isHardwareTested) {
        callout.hidden = false;
        callout.className = 'notice notice-warn';
        callout.innerHTML = `
          <div><strong>Не тестировалось на реальных наушниках (риск 50/50):</strong> ${esc(d.modelDisplayName)} (${esc(d.modelCode)}, сток DAC ${d.stockMaxVolumeDb.toFixed(1)} дБ) прошли только статическую проверку. Прежде чем брать на себя риск, рекомендуется снять логи диагностики и скинуть их на GitHub для проверки.</div>
          <div class="notice-actions">
            <button type="button" class="btn btn-secondary btn-sm" data-callout-action="exportDiag">Экспорт диагностики</button>
            <button type="button" class="btn btn-quiet btn-sm" data-callout-action="openIssues">Скинуть логи на GitHub</button>
          </div>
        `;
        callout.querySelector('[data-callout-action="exportDiag"]')?.addEventListener('click', () => triggerDiagnosticsExport());
        callout.querySelector('[data-callout-action="openIssues"]')?.addEventListener('click', () => openExternal(`${state.env.repoUrl || 'https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher'}/issues`));
      } else {
        callout.hidden = false;
        callout.className = 'notice notice-ok';
        callout.textContent = `${d.modelDisplayName} (${d.modelCode}, сток DAC ${d.stockMaxVolumeDb.toFixed(1)} дБ): проверено на реальных наушниках, можно шить. Автор не несёт ответственности за возможные сбои в процессе прошивки не по его вине (разрыв Bluetooth, закрытый кейс, разряд батареи).`;
      }

      if (d.isLdacSupported) {
        const arcSel = $('archive-model-select');
        if ([...arcSel.options].some((o) => o.value === d.modelCode)) {
          arcSel.value = d.modelCode;
        }
      }
    }

    updateConnectionButtons();
    syncBuildOptionsUI();
    renderInspectedFile();
  }

  function setStepState(num, status, badgeText, descText) {
    const row = $(`step-${num}`);
    row.dataset.status = status;
    $(`step-${num}-badge`).textContent = badgeText || '';
    if (descText) {
      $(`step-${num}-desc`).textContent = descText;
    }
  }

  function updatePipelineActions() {
    const d = state.device;
    const canOperate = d.connected && d.isLdacSupported;
    const flashing = ['initializing', 'uploading', 'verifying'].includes(state.fota.state);

    const btnBk = $('btn-backup-only');
    btnBk.disabled = !canOperate || flashing || state.busyBackup || state.busyPrepare;
    btnBk.textContent = state.busyBackup ? 'Сохранение...' : 'Сохранить сток';

    $('btn-backup-connected-tab').disabled = !canOperate || flashing || state.busyBackup;

    const hasAnyPatchOpt = state.buildOptions.codecs.length > 0 || state.buildOptions.volumeBoostDb >= 0.05;
    const btnPrep = $('btn-prepare-auto');
    btnPrep.disabled = !canOperate || !state.env.patcherAvailable || !hasAnyPatchOpt || flashing || state.busyPrepare;
    btnPrep.textContent = state.busyPrepare ? 'Сборка...' : 'Бэкап и сборка';

    ['chk-codec-ldac', 'chk-codec-aptx-hd', 'chk-codec-aptx', 'vol-boost-slider', 'auto-opt-select'].forEach((id) => {
      const el = $(id);
      if (el) el.disabled = flashing || state.busyPrepare;
    });

    const hasBackup = canOperate && d.swVersion && state.backups.some(
      (b) => b.modelCode === d.modelCode && b.fwVersion.toLowerCase() === d.swVersion.toLowerCase()
    );
    if (hasBackup && $('step-1').dataset.status === 'idle') {
      setStepState(1, 'done', 'Сток сохранён', `Оригинальный сток ${d.swVersion} уже верифицирован в хранилище.`);
    }

    const readyForAutoFlash = canOperate && state.autoBuild && state.autoBuild.builtPath && !flashing && !state.busyPrepare;
    $('btn-flash-auto').disabled = !readyForAutoFlash;
  }

  // ---------- Local .bin Inspection & Prebuilt ----------
  function renderInspectedFile() {
    const box = $('inspect-box');
    const info = state.inspected;
    if (!info) {
      box.hidden = true;
      return;
    }
    box.hidden = false;
    $('ins-filename').textContent = info.fileName;
    $('ins-status').textContent = info.statusMessage;
    $('ins-model').textContent = `${info.modelDisplayName} (${info.detectedModel})`;
    $('ins-version').textContent = info.fwVersion || 'Не определена';
    $('ins-chip').textContent = info.chip;
    $('ins-bootflag').textContent = info.isUnsigned ? '0x0000 (не подписана)' : `${info.bootFlagHex} (заблокировано)`;
    $('ins-size').textContent = `${fmtBytes(info.fileSize)}, свободно ${info.freeHeadroomKB.toFixed(1)} КБ`;
    $('ins-crc').textContent = info.fotaCrc32;
    const codecsArr = info.detectedCodecs || [];
    $('ins-codecs').textContent = codecsArr.length ? codecsArr.join(' + ') : 'Сток (SBC / AAC / SSC)';
    $('ins-volume').textContent = info.volumeBoostSummary || 'Сток (без изменений)';

    const pill = $('ins-kind-pill');
    if (!info.validFota || !info.isUnsigned) {
      pill.textContent = 'Несовместим';
      pill.className = 'state-chip is-err';
    } else if (info.isLdacPatched) {
      pill.textContent = codecsArr.length ? codecsArr.join(' + ') : 'Сток + DAC';
      pill.className = 'state-chip is-ldac';
    } else {
      pill.textContent = 'Сток BES';
      pill.className = 'state-chip is-stock';
    }

    const canPatchLocal = info.validFota && info.patcherCompatible && !info.isLdacPatched && state.env.patcherAvailable;
    const btnPatch = $('btn-patch-selected');
    btnPatch.hidden = !canPatchLocal;
    btnPatch.disabled = state.buildOptions.codecs.length === 0 && state.buildOptions.volumeBoostDb < 0.05;
    const presetLine = $('ins-patch-preset');
    presetLine.hidden = !canPatchLocal;
    presetLine.textContent = `Параметры сборки: ${formatPresetSummary()} (задаются во вкладке «Автосборка»).`;

    const flashing = ['initializing', 'uploading', 'verifying'].includes(state.fota.state);
    const modelMismatch = state.device.connected
      && state.device.modelCode !== 'UNKNOWN'
      && info.detectedModel !== 'UNKNOWN'
      && info.detectedModel !== state.device.modelCode;

    const canFlash = state.device.connected && info.validFota && !flashing && !modelMismatch && (!info.isLdacPatched || info.isUnsigned);
    const btnFlash = $('btn-flash-selected');
    btnFlash.disabled = !canFlash;
    if (modelMismatch) {
      btnFlash.textContent = `Другая модель (${info.detectedModel} != ${state.device.modelCode})`;
    } else {
      btnFlash.textContent = info.isLdacPatched ? 'Прошить кастом' : 'Прошить .bin';
    }
  }

  function renderPrebuiltImages() {
    const list = $('prebuilt-list');
    $('prebuilt-count').textContent = String(state.prebuilt.length);
    if (!state.prebuilt.length) {
      list.innerHTML = '<p class="empty-note">Собранных образов пока нет.</p>';
      return;
    }
    list.innerHTML = state.prebuilt.map((img, i) => {
      const tags = [];
      if (img.detectedCodecs && img.detectedCodecs.length) tags.push(img.detectedCodecs.join(' + '));
      if (img.volumeBoostSummary) tags.push(`DAC ${img.volumeBoostSummary.split(' ')[0]}`);
      const tagStr = tags.length ? ` | ${tags.join(', ')}` : '';
      return `
      <div class="flat-item">
        <div class="flat-item-meta">
          <div class="flat-item-title mono" title="${esc(img.path)}">${esc(img.fileName)}</div>
          <div class="flat-item-sub">${esc(img.modelDisplayName)} (${esc(img.detectedModel)}), ${fmtBytes(img.fileSize)}${esc(tagStr)}</div>
        </div>
        <button type="button" class="btn btn-secondary btn-sm" data-pick-prebuilt="${i}">Выбрать</button>
      </div>
    `;
    }).join('');

    list.querySelectorAll('[data-pick-prebuilt]').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.inspected = state.prebuilt[Number(btn.dataset.pickPrebuilt)];
        renderInspectedFile();
      });
    });
  }

  // ---------- Stock Backups Vault ----------
  function renderBackups() {
    $('nav-backup-count').textContent = String(state.backups.length);
    const tbody = $('backups-tbody');
    if (!state.backups.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="table-empty">Хранилище пусто. Подключите наушники или скачайте сток из официального архива ниже.</td></tr>';
      updatePipelineActions();
      return;
    }

    const flashing = ['initializing', 'uploading', 'verifying'].includes(state.fota.state);
    tbody.innerHTML = state.backups.map((b, idx) => {
      const sameModel = state.device.connected && (state.device.modelCode === b.modelCode || state.device.modelCode === 'UNKNOWN');
      const revealLbl = state.env.platform === 'android'
        ? 'Поделиться'
        : (state.env.platform === 'windows' ? 'Папка' : 'Finder');
      return `
        <tr>
          <td><strong>${esc(b.modelDisplayName)}</strong> <span class="mono muted">${esc(b.modelCode)}</span></td>
          <td class="mono">${esc(b.fwVersion)}</td>
          <td class="mono">${fmtBytes(b.fileSize)}</td>
          <td class="mono" title="SHA256: ${esc(b.sha256)}">${esc(b.fotaCrc32)} / ${esc(b.sha256.slice(0, 8))}</td>
          <td>${fmtDate(b.createdAt)}</td>
          <td class="col-right">
            <div class="row-actions">
              <button type="button" class="btn btn-primary btn-sm" data-restore-idx="${idx}" ${(!sameModel || flashing) ? 'disabled' : ''}>Откатить</button>
              <button type="button" class="btn btn-secondary btn-sm" data-patch-bk="${idx}" ${!state.env.patcherAvailable ? 'disabled' : ''}>Собрать кастом</button>
              <button type="button" class="btn btn-quiet btn-sm" data-reveal-bk="${idx}">${revealLbl}</button>
              <button type="button" class="btn btn-danger-quiet btn-sm" data-del-bk="${esc(b.id)}">Удалить</button>
            </div>
          </td>
        </tr>
      `;
    }).join('');

    tbody.querySelectorAll('[data-restore-idx]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const b = state.backups[Number(btn.dataset.restoreIdx)];
        requestFlashConfirmation({
          path: b.filePath,
          fileName: b.fileName,
          fwVersion: b.fwVersion,
          modelCode: b.modelCode,
          modelDisplayName: b.modelDisplayName,
          crc32: b.fotaCrc32,
          requireBackup: false,
          isStockRestore: true,
        });
      });
    });

    tbody.querySelectorAll('[data-patch-bk]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const b = state.backups[Number(btn.dataset.patchBk)];
        showToast('info', `Запуск патчера (${formatPresetSummary()}) для ${b.fileName}...`);
        switchView('flash');
        selectSubtab('custom');
        postNative('patchLocalStock', {
          path: b.filePath,
          opt: $('auto-opt-select').value,
          codecs: state.buildOptions.codecs,
          volumeBoostDb: state.buildOptions.volumeBoostDb,
        });
      });
    });

    tbody.querySelectorAll('[data-reveal-bk]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const b = state.backups[Number(btn.dataset.revealBk)];
        postNative('revealInFinder', { path: b.filePath });
      });
    });

    tbody.querySelectorAll('[data-del-bk]').forEach((btn) => {
      btn.addEventListener('click', () => {
        postNative('deleteBackup', { id: btn.dataset.delBk });
      });
    });

    updatePipelineActions();
  }

  // ---------- FOTA Progress ----------
  function renderFotaProgress(snap) {
    state.fota = snap;
    const panel = $('fota-live-panel');
    const active = ['initializing', 'uploading', 'verifying', 'rebooting'].includes(snap.state);
    panel.hidden = !active;

    if (active) {
      const titles = {
        initializing: 'Открытие FOTA-сессии',
        uploading: `Передача ${snap.targetFileName || 'прошивки'}`,
        verifying: 'Проверка контрольной суммы',
        rebooting: 'Установка и перезагрузка наушников',
      };
      $('fota-live-title').textContent = titles[snap.state] || 'Прошивка';
      $('fota-live-msg').textContent = snap.message;
      $('fota-live-pct').textContent = `${snap.percent}%`;
      $('fota-progress-bar').setAttribute('aria-valuenow', String(snap.percent));
      $('fota-progress-fill').style.width = `${snap.percent}%`;
      $('fota-meta-bytes').textContent = `${fmtBytes(snap.bytesSent)} / ${fmtBytes(snap.totalBytes)}`;
      $('fota-meta-speed').textContent = `${snap.speedKBps.toFixed(1)} КБ/с`;
      $('fota-meta-eta').textContent = fmtEta(snap.etaSeconds);
      $('fota-meta-mtu').textContent = snap.mtu ? `${snap.mtu} Б / #${snap.segmentId} (0x${snap.segmentOffset.toString(16)})` : '--';
      $('btn-cancel-flash').hidden = snap.state === 'rebooting';
    }

    updateConnectionButtons();
    updatePipelineActions();
    renderInspectedFile();
    renderBackups();
  }

  // ---------- Logs ----------
  function renderLogs() {
    const box = $('log-console');
    const f = state.logFilter;
    const visible = state.logs.filter((l) => {
      if (f === 'all') return true;
      if (f === 'fota') return l.level === 'fota' || l.level === 'bt' || l.level === 'spp';
      if (f === 'error') return l.level === 'error' || l.level === 'warn';
      return l.level === f;
    });

    if (!visible.length) {
      box.innerHTML = '<div class="muted">Записей пока нет.</div>';
      return;
    }

    box.innerHTML = visible.map((l) => `
      <div class="log-line">
        <span class="log-t">${esc(l.time)}</span>
        <span class="log-l" data-lvl="${esc(l.level)}">[${esc(l.level.toUpperCase())}]</span>
        <span class="log-m">${esc(l.message)}</span>
      </div>
    `).join('');
    box.scrollTop = box.scrollHeight;
  }

  document.querySelectorAll('.filter-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      state.logFilter = btn.dataset.filter;
      document.querySelectorAll('.filter-btn').forEach((b) => b.setAttribute('aria-pressed', String(b === btn)));
      renderLogs();
    });
  });

  // ---------- Native <dialog> Confirmation & Post-Flash Donate Reminder ----------
  const confirmDialog = $('confirm-flash-dialog');
  const postFlashDialog = $('post-flash-dialog');

  function showPostFlashDonateDialog(targetFwVersion) {
    const lead = $('post-flash-lead');
    const verSuffix = targetFwVersion ? ` (${targetFwVersion})` : '';
    lead.textContent = `Прошивка${verSuffix} успешно передана. Не закрывайте кейс: наушники установят обновление и перезагрузятся самостоятельно через 30-60 секунд.`;
    postFlashDialog.returnValue = '';
    if (!postFlashDialog.open) {
      postFlashDialog.showModal();
    }
  }

  postFlashDialog.addEventListener('close', () => {
    const choice = postFlashDialog.returnValue;
    postFlashDialog.returnValue = '';
    if (choice === 'donate') {
      openExternal(state.env.donateUrl || 'https://pay.cloudtips.ru/p/d783fec6');
    }
  });

  function requestFlashConfirmation(cfg) {
    state.pendingFlash = cfg;
    const d = state.device;
    $('confirm-dialog-title').textContent = cfg.isStockRestore
      ? 'Откат на стоковую прошивку'
      : 'Прошивка кастомного образа';
    $('confirm-dialog-lead').textContent = cfg.isStockRestore
      ? 'Оригинальный сток будет передан на наушники по Samsung FOTA.'
      : 'Держите оба наушника рядом с Mac, не закрывайте кейс и не выключайте Bluetooth.';

    const patchDescParts = [];
    if (cfg.detectedCodecs) patchDescParts.push(cfg.detectedCodecs);
    if (cfg.volumeBoostSummary) patchDescParts.push(`DAC ${cfg.volumeBoostSummary}`);
    const patchSummaryRow = !cfg.isStockRestore && patchDescParts.length
      ? `<div class="dialog-kv"><dt>Состав патча</dt><dd class="mono">${esc(patchDescParts.join(' | '))}</dd></div>`
      : '';

    $('confirm-dialog-summary').innerHTML = `
      <div class="dialog-kv"><dt>Устройство</dt><dd>${esc(d.modelDisplayName || d.name)} (${esc(d.modelCode)})</dd></div>
      <div class="dialog-kv"><dt>Установлено сейчас</dt><dd class="mono">${esc(d.swVersion || 'Неизвестно')}</dd></div>
      <div class="dialog-kv"><dt>Целевой файл</dt><dd class="mono">${esc(cfg.fileName)}</dd></div>
      ${patchSummaryRow}
      <div class="dialog-kv"><dt>FOTA CRC32</dt><dd class="mono">${esc(cfg.crc32 || '-')}</dd></div>
      <div class="dialog-kv"><dt>Заряд L / R</dt><dd class="mono">${d.batteryLeft >= 0 ? `${d.batteryLeft}% / ${d.batteryRight}%` : 'Нет данных'}</dd></div>
      <div class="dialog-kv"><dt>Бэкап стока</dt><dd>${cfg.isStockRestore ? 'Откат из бэкапа' : (cfg.requireBackup ? 'Гарантирован' : 'Отключён')}</dd></div>
    `;

    const warn = $('confirm-dialog-warn');
    const lowBatt = (d.batteryLeft >= 0 && d.batteryLeft < 25) || (d.batteryRight >= 0 && d.batteryRight < 25);
    const battNote = lowBatt ? ` Заряд ниже 25% (${d.batteryLeft}% / ${d.batteryRight}%): рекомендуется подзарядить перед прошивкой.` : '';
    const isTestedModel = Boolean(d.isHardwareTested) && (!cfg.modelCode || cfg.modelCode === 'R510');

    if (!cfg.isStockRestore && !isTestedModel) {
      warn.hidden = false;
      warn.className = 'notice notice-warn';
      warn.textContent = `НЕ ТЕСТИРОВАЛОСЬ НА ЖЕЛЕЗЕ (риск 50/50): ${d.modelDisplayName} (${d.modelCode}) не проверялись на физических наушниках. Рекомендуется сначала экспортировать диагностику во вкладке «Журнал» и скинуть файл на GitHub (Issues), прежде чем брать на себя риск.${battNote}`;
    } else if (lowBatt) {
      warn.hidden = false;
      warn.className = 'notice notice-warn';
      warn.textContent = `Заряд наушников ниже 25% (${d.batteryLeft}% / ${d.batteryRight}%). Рекомендуется зарядить их перед обновлением. Автор не несёт ответственности за возможные сбои в процессе прошивки не по его вине.`;
    } else {
      warn.hidden = false;
      warn.className = 'notice';
      warn.textContent = cfg.isStockRestore
        ? 'Откат на официальный сток. Автор не несёт ответственности за возможные сбои в процессе прошивки не по его вине (разрыв Bluetooth, закрытый кейс, разряд аккумулятора).'
        : 'Модель проверена на железе: прошивать можно, но автор не несёт ответственности за возможные сбои в процессе прошивки не по его вине (разрыв Bluetooth, закрытый кейс, разряд аккумулятора).';
    }

    $('confirm-dialog-submit').textContent = cfg.isStockRestore ? 'Восстановить сток' : 'Начать прошивку';
    confirmDialog.returnValue = '';
    confirmDialog.showModal();
  }

  confirmDialog.addEventListener('close', () => {
    const choice = confirmDialog.returnValue;
    confirmDialog.returnValue = '';
    const cfg = state.pendingFlash;
    state.pendingFlash = null;
    if (choice === 'confirm' && cfg) {
      postNative('startFlash', {
        path: cfg.path,
        requireBackup: cfg.requireBackup,
        isStockRestore: cfg.isStockRestore,
      });
    }
  });

  // ---------- Controls ----------
  $('btn-refresh-devices').addEventListener('click', () => postNative('refreshDevices'));
  $('btn-quit-buds-mgr').addEventListener('click', () => postNative('quitBudsManager'));

  $('btn-connect').addEventListener('click', () => {
    if (state.device.connected) {
      postNative('disconnect');
    } else {
      const sel = $('device-select');
      if (!sel.value) return;
      const opt = sel.options[sel.selectedIndex];
      postNative('connect', { address: sel.value, name: opt?.dataset?.name || sel.value });
    }
  });

  $('btn-open-backups-dir').addEventListener('click', () => postNative('revealInFinder', { path: state.env.backupsDir }));

  $('btn-backup-only').addEventListener('click', () => {
    state.busyBackup = true;
    updatePipelineActions();
    setStepState(1, 'running', 'Загрузка...', 'Скачивание и проверка стокового FOTA .bin...');
    postNative('backupCurrentStock');
  });

  $('btn-backup-connected-tab').addEventListener('click', () => {
    state.busyBackup = true;
    updatePipelineActions();
    showToast('info', 'Сохранение стока подключённых наушников...');
    postNative('backupCurrentStock');
  });

  ['chk-codec-ldac', 'chk-codec-aptx-hd', 'chk-codec-aptx'].forEach((id) => {
    $(id).addEventListener('change', () => {
      syncBuildOptionsUI();
      renderInspectedFile();
    });
  });

  $('vol-boost-slider').addEventListener('input', () => {
    syncBuildOptionsUI();
    renderInspectedFile();
  });

  $('btn-prepare-auto').addEventListener('click', () => {
    state.autoBuild = null;
    state.busyPrepare = true;
    updatePipelineActions();
    $('auto-ready-summary').hidden = true;
    setStepState(1, 'running', 'Загрузка...', 'Проверка или загрузка оригинального стока...');
    setStepState(2, 'idle', '', `После сохранения стока соберётся образ (${formatPresetSummary()}).`);
    setStepState(3, 'idle', '');
    postNative('prepareAutoLdac', {
      opt: $('auto-opt-select').value,
      codecs: state.buildOptions.codecs,
      volumeBoostDb: state.buildOptions.volumeBoostDb,
    });
  });

  $('btn-flash-auto').addEventListener('click', () => {
    if (!state.autoBuild) return;
    requestFlashConfirmation({
      path: state.autoBuild.builtPath,
      fileName: state.autoBuild.builtFileName,
      fwVersion: state.autoBuild.builtFwVersion,
      modelCode: state.device.modelCode,
      modelDisplayName: state.device.modelDisplayName,
      crc32: state.autoBuild.builtCrc32,
      detectedCodecs: state.autoBuild.detectedCodecs || '',
      volumeBoostSummary: state.autoBuild.volumeBoostSummary || '',
      requireBackup: true,
      isStockRestore: false,
    });
  });

  $('btn-cancel-flash').addEventListener('click', () => postNative('cancelFlash'));
  $('btn-pick-bin').addEventListener('click', () => postNative('pickBinFile', { purpose: 'flash' }));
  $('btn-import-backup').addEventListener('click', () => postNative('pickBinFile', { purpose: 'importBackup' }));

  $('btn-patch-selected').addEventListener('click', () => {
    if (!state.inspected) return;
    showToast('info', `Сборка (${formatPresetSummary()}) для ${state.inspected.fileName}...`);
    postNative('patchLocalStock', {
      path: state.inspected.path,
      opt: $('auto-opt-select').value,
      codecs: state.buildOptions.codecs,
      volumeBoostDb: state.buildOptions.volumeBoostDb,
    });
  });

  $('btn-flash-selected').addEventListener('click', () => {
    const info = state.inspected;
    if (!info) return;
    requestFlashConfirmation({
      path: info.path,
      fileName: info.fileName,
      fwVersion: info.fwVersion,
      modelCode: info.detectedModel,
      modelDisplayName: info.modelDisplayName,
      crc32: info.fotaCrc32,
      detectedCodecs: (info.detectedCodecs || []).join(', '),
      volumeBoostSummary: info.volumeBoostSummary || '',
      requireBackup: $('chk-backup-before-custom').checked,
      isStockRestore: !info.isLdacPatched,
    });
  });

  $('btn-fetch-archive').addEventListener('click', () => {
    const code = $('archive-model-select').value;
    state.busyArchive = true;
    $('btn-fetch-archive').disabled = true;
    $('btn-fetch-archive').textContent = 'Загрузка...';
    $('archive-list').innerHTML = '<p class="empty-note">Загрузка списка официальных прошивок...</p>';
    postNative('listRemoteArchive', { modelCode: code });
  });

  const SPP_MSG_NAMES = {
    0x22: 'DEBUG_SKU',
    0x24: 'DEBUG_GET_VERSION',
    0x26: 'DEBUG_GET_ALL_DATA',
    0x28: 'DEBUG_BUILD_INFO',
    0x29: 'DEBUG_SERIAL_NUMBER',
    0x60: 'STATUS_UPDATED',
    0x61: 'EXTENDED_STATUS_UPDATED',
    0x63: 'VERSION_INFO',
    0x68: 'VERSION_INFO_LONG',
    0x88: 'MANAGER_INFO',
    0xB4: 'FOTA_DEVICE_INFO_SW_VERSION',
    0xB9: 'FOTA_RESULT',
    0xBA: 'FOTA_EMERGENCY',
    0xBB: 'FOTA_OPEN',
    0xBC: 'FOTA_CONTROL',
    0xBD: 'FOTA_DOWNLOAD_DATA',
    0xBE: 'FOTA_UPDATE',
  };

  function buildDiagnosticsBundle() {
    const now = new Date();
    const pad = (n) => String(n).padStart(2, '0');
    const stamp = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}_${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
    const modelTag = (state.device && state.device.modelCode && state.device.modelCode !== 'UNKNOWN')
      ? state.device.modelCode
      : (state.inspected && state.inspected.detectedModel && state.inspected.detectedModel !== 'UNKNOWN'
        ? state.inspected.detectedModel
        : 'NO_DEVICE');
    const fileName = `buds_diag_${modelTag}_${stamp}.json`;

    const report = {
      schemaVersion: 1,
      generatedAt: now.toISOString(),
      targetArchPolicy: 'ARMv8-M Mainline (Cortex-M33, FPv5-SP, zero ARMv8.1-M LE/WLS/CSEL)',
      environment: state.env,
      pairedDevices: state.paired,
      connectedDevice: state.device,
      rawEarbudFramesLatest: state.sppRawLatest,
      sppTrace: state.sppTrace,
      fotaState: state.fota,
      buildOptions: state.buildOptions,
      autoBuild: state.autoBuild,
      inspectedFile: state.inspected,
      backups: state.backups.map((b) => ({
        id: b.id,
        modelCode: b.modelCode,
        fwVersion: b.fwVersion,
        fileName: b.fileName,
        fileSize: b.fileSize,
        fotaCrc32: b.fotaCrc32,
        sha256: b.sha256,
        createdAt: b.createdAt,
        source: b.source,
      })),
      prebuiltImages: state.prebuilt.map((p) => ({
        fileName: p.fileName,
        fileSize: p.fileSize,
        detectedModel: p.detectedModel,
        fwVersion: p.fwVersion,
        chip: p.chip,
        chipSubsys: p.chipSubsys || '',
        bootMagicHex: p.bootMagicHex || '',
        bootFlagHex: p.bootFlagHex,
        isUnsigned: p.isUnsigned,
        fotaCrc32: p.fotaCrc32,
        sha256: p.sha256,
        detectedCodecs: p.detectedCodecs || [],
        volumeBoostSummary: p.volumeBoostSummary || '',
        freeHeadroomKB: p.freeHeadroomKB,
        trailerSummary: p.trailerSummary || '',
      })),
      logs: state.logs,
    };

    return { fileName, content: JSON.stringify(report, null, 2) };
  }

  function triggerDiagnosticsExport() {
    if (state.busyExportDiag) return;
    const btn = $('btn-export-diag');
    const flashing = ['initializing', 'uploading', 'verifying'].includes(state.fota.state);

    const finalizeExport = () => {
      const { fileName, content } = buildDiagnosticsBundle();
      postNative('exportDiagnostics', { fileName, content });
      state.busyExportDiag = false;
      if (btn) {
        btn.disabled = false;
        btn.textContent = 'Экспорт диагностики';
      }
    };

    if (state.device.connected && !flashing) {
      state.busyExportDiag = true;
      if (btn) {
        btn.disabled = true;
        btn.textContent = 'Опрос наушников...';
      }
      postNative('requestDebugSnapshot');
      setTimeout(finalizeExport, 650);
    } else {
      finalizeExport();
    }
  }

  $('btn-export-diag').addEventListener('click', () => triggerDiagnosticsExport());
  $('btn-open-issues')?.addEventListener('click', () => openExternal(`${state.env.repoUrl || 'https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher'}/issues`));

  $('btn-copy-logs').addEventListener('click', () => {
    const txt = state.logs.map((l) => `${l.time} [${l.level.toUpperCase()}] ${l.message}`).join('\n');
    postNative('copyText', { text: txt });
    showToast('success', 'Журнал скопирован');
  });

  $('btn-clear-logs').addEventListener('click', () => {
    state.logs = [];
    state.sppTrace = [];
    renderLogs();
  });

  // ---------- Author, Donate & Update Checker ----------
  function openExternal(url) {
    if (!url) return;
    postNative('openExternalUrl', { url });
  }

  $('btn-sidebar-donate').addEventListener('click', () => openExternal(state.env.donateUrl || 'https://pay.cloudtips.ru/p/d783fec6'));
  $('btn-donate-main').addEventListener('click', () => openExternal(state.env.donateUrl || 'https://pay.cloudtips.ru/p/d783fec6'));
  $('btn-open-repo').addEventListener('click', () => openExternal(state.env.repoUrl || 'https://github.com/Tsifrokayf/GalaxyBudsLDACFlasher'));
  $('btn-open-author').addEventListener('click', () => openExternal('https://github.com/Tsifrokayf'));

  $('btn-check-updates').addEventListener('click', () => {
    state.checkingUpdates = true;
    $('btn-check-updates').disabled = true;
    $('btn-check-updates').textContent = 'Проверка...';
    $('upd-status-chip').textContent = 'Проверка...';
    $('upd-status-chip').className = 'state-chip';
    postNative('checkUpdates', { manual: true });
  });

  $('btn-install-update').addEventListener('click', () => {
    const info = state.updateInfo;
    if (!info) return;
    const url = info.downloadUrl || info.releaseUrl || state.env.repoUrl;
    if (state.env.platform === 'android' && info.downloadUrl && info.downloadUrl.endsWith('.apk')) {
      $('btn-install-update').disabled = true;
      $('btn-install-update').textContent = 'Загрузка APK...';
      postNative('downloadAndInstallApk', { url: info.downloadUrl, fileName: info.fileName || 'GalaxyBudsFlasher.apk' });
    } else {
      openExternal(url);
    }
  });

  function renderUpdateState(info) {
    state.checkingUpdates = false;
    state.updateInfo = info;
    $('btn-check-updates').disabled = false;
    $('btn-check-updates').textContent = 'Проверить обновления';

    const chip = $('upd-status-chip');
    const notice = $('upd-notice');
    const headline = $('upd-headline');
    const sub = $('upd-sub');
    const list = $('upd-changelog');
    const btnInst = $('btn-install-update');
    const dot = $('nav-update-dot');

    if (!info || !info.ok) {
      chip.textContent = 'Недоступно';
      chip.className = 'state-chip is-warn';
      notice.className = 'notice notice-warn';
      headline.textContent = `Установлена версия v${state.env.appVersion || '1.1.0'}`;
      sub.textContent = (info && info.error) ? info.error : 'Не удалось связаться с GitHub для проверки обновлений.';
      list.hidden = true;
      btnInst.hidden = true;
      dot.hidden = true;
      return;
    }

    const cl = Array.isArray(info.changelog) ? info.changelog : [];
    if (cl.length) {
      list.hidden = false;
      list.innerHTML = cl.map((line) => `<li>${esc(line)}</li>`).join('');
    } else {
      list.hidden = true;
    }

    if (info.hasUpdate) {
      chip.textContent = `Доступна v${info.remoteVersion}`;
      chip.className = 'state-chip is-stock';
      notice.className = 'notice notice-ok';
      headline.textContent = `Доступно обновление: v${info.localVersion} -> v${info.remoteVersion}`;
      sub.textContent = info.updatedAt ? `Дата релиза: ${info.updatedAt}` : 'Рекомендуется обновиться до последней версии.';
      btnInst.hidden = false;
      btnInst.disabled = false;
      btnInst.textContent = (state.env.platform === 'android' && info.downloadUrl && info.downloadUrl.endsWith('.apk'))
        ? `Скачать и установить APK`
        : `Скачать v${info.remoteVersion}`;
      dot.hidden = false;
      if (info.manual) {
        showToast('success', `Доступна новая версия v${info.remoteVersion}`);
      }
    } else {
      chip.textContent = 'Актуально';
      chip.className = 'state-chip is-ok';
      notice.className = 'notice';
      headline.textContent = `Установлена актуальная версия v${info.localVersion}`;
      sub.textContent = info.updatedAt ? `Последний релиз проверен (${info.updatedAt}).` : 'Новых обновлений нет.';
      btnInst.hidden = true;
      dot.hidden = true;
      if (info.manual) {
        showToast('info', `Установлена последняя версия v${info.localVersion}`);
      }
    }
  }

  // ---------- Native -> JS Event Bus ----------
  window.__onNativeEvent = ({ event, payload }) => {
    switch (event) {
      case 'pairedDevices':
        state.paired = payload || [];
        renderPairedDevices();
        break;

      case 'deviceState':
        state.device = payload || { connected: false, connecting: false };
        renderDeviceState();
        break;

      case 'backups':
        state.backups = payload || [];
        renderBackups();
        break;

      case 'prebuiltImages':
        state.prebuilt = payload || [];
        renderPrebuiltImages();
        break;

      case 'inspectedFile':
        state.inspected = payload;
        renderInspectedFile();
        break;

      case 'environment': {
        state.env = { ...state.env, ...(payload || {}) };
        $('backups-dir-label').textContent = state.env.backupsDir || '';
        const plat = state.env.platform || 'macos';
        const ver = state.env.appVersion || '1.1.0';
        const author = state.env.author || 'Tsifrokayf';
        const platLabels = { macos: 'macOS', windows: 'Windows', android: 'Android' };
        const platLabel = platLabels[plat] || plat;

        $('sidebar-version-author').textContent = `v${ver} · ${author}`;
        $('about-version-platform').textContent = `v${ver} (${platLabel})`;

        const optLbl = $('opt-compiler-label');
        const optFld = $('opt-compiler-field');
        const showOpt = plat === 'macos';
        if (optLbl) optLbl.hidden = !showOpt;
        if (optFld) optFld.hidden = !showOpt;

        const btnDir = $('btn-open-backups-dir');
        if (plat === 'android') {
          btnDir.hidden = true;
        } else {
          btnDir.hidden = false;
          btnDir.textContent = plat === 'windows' ? 'Папка бэкапов в Explorer' : 'Папка бэкапов в Finder';
        }

        $('env-patcher-status').textContent = state.env.patcherModeLabel
          || (state.env.patcherAvailable ? 'Патчер: GalaxyBudsLDAC готов' : 'Патчер: не найден (только готовые .bin)');

        if (state.env.budsManagerRunning) {
          $('device-bar-hint').textContent = 'Запущен Galaxy Buds Manager (занимает SPP)';
          $('device-bar-hint').className = 'toolbar-note is-warn';
          $('btn-quit-buds-mgr').hidden = false;
        } else {
          $('device-bar-hint').textContent = plat === 'android'
            ? 'Bluetooth RFCOMM готов'
            : 'Канал SPP свободен';
          $('device-bar-hint').className = 'toolbar-note';
          $('btn-quit-buds-mgr').hidden = true;
        }
        updatePipelineActions();
        break;
      }

      case 'updateStatus':
        renderUpdateState(payload);
        break;

      case 'apkInstallStatus':
        if (payload && payload.done) {
          $('btn-install-update').disabled = false;
          $('btn-install-update').textContent = 'Скачать и установить APK';
        }
        if (payload && payload.message) {
          showToast(payload.ok ? 'success' : 'error', payload.message);
        }
        break;

      case 'backupReady':
        state.busyBackup = false;
        setStepState(1, 'done', 'Сохранён', `Сток ${payload.fwVersion} (${payload.fileName}) проверен и сохранён.`);
        updatePipelineActions();
        showToast('success', `Бэкап стока сохранён: ${payload.fileName}`);
        break;

      case 'pipelineStep':
        if (payload.phase === 'backup') {
          setStepState(1, payload.percent >= 100 ? 'done' : 'running', payload.percent >= 100 ? 'Сохранён' : `${payload.percent}%`, payload.message);
        } else if (payload.phase === 'patch') {
          setStepState(2, payload.percent >= 100 ? 'done' : 'running', payload.percent >= 100 ? 'Собран' : `${payload.percent}%`, payload.message);
        }
        break;

      case 'autoBuildReady':
        state.busyBackup = false;
        state.busyPrepare = false;
        state.autoBuild = payload;
        setStepState(1, 'done', 'Сохранён', `Сток ${payload.backupVersion} (SHA256 ${payload.backupSha256.slice(0, 12)}...) готов к откату.`);
        setStepState(2, 'done', 'Собран', `${payload.builtFileName} (${payload.chip}, свободно ${payload.freeHeadroomKB} КБ).`);
        setStepState(3, 'done', 'Готово');
        const extraBits = [];
        if (payload.detectedCodecs) extraBits.push(payload.detectedCodecs);
        if (payload.volumeBoostSummary) extraBits.push(`DAC ${payload.volumeBoostSummary}`);
        const extraStr = extraBits.length ? ` | ${extraBits.join(' | ')}` : '';
        $('auto-ready-summary').hidden = false;
        $('auto-ready-summary').textContent = `${payload.builtFileName}${extraStr} | ${fmtBytes(Number(payload.builtSize))} | CRC32 ${payload.builtCrc32} | Flash свободно ${payload.freeHeadroomKB} КБ`;
        updatePipelineActions();
        showToast('success', 'Бэкап сохранён, кастомный образ готов к прошивке');
        break;

      case 'pipelineError':
        state.busyBackup = false;
        state.busyPrepare = false;
        if ($('step-1').dataset.status === 'running') {
          setStepState(1, 'error', 'Ошибка', payload.message);
        } else {
          setStepState(2, 'error', 'Ошибка', payload.message);
        }
        updatePipelineActions();
        showToast('error', payload.message);
        break;

      case 'fotaProgress':
        renderFotaProgress(payload);
        break;

      case 'fotaFinished':
        showToast('success', 'Передача 100% завершена. Не закрывайте кейс, наушники перезагрузятся сами.');
        showPostFlashDonateDialog(payload && payload.targetFwVersion ? payload.targetFwVersion : '');
        break;

      case 'fotaError':
        showToast('error', payload.message);
        renderFotaProgress({ state: 'ready', percent: 0 });
        break;

      case 'remoteArchive': {
        state.busyArchive = false;
        $('btn-fetch-archive').disabled = false;
        $('btn-fetch-archive').textContent = 'Показать прошивки';
        const box = $('archive-list');
        const entries = payload.entries || [];
        if (!entries.length) {
          box.innerHTML = '<p class="empty-note">Прошивки для этой модели не найдены.</p>';
          break;
        }
        box.innerHTML = entries.slice(0, 14).map((e, i) => `
          <div class="flat-item">
            <div class="flat-item-meta">
              <div class="flat-item-title mono">${esc(e.fwVersion)} <span class="muted">(${esc(e.fileName)})</span></div>
              <div class="flat-item-sub">${fmtBytes(e.size)}, официальный архив</div>
            </div>
            <button type="button" class="btn btn-secondary btn-sm" data-dl-arc="${i}">Скачать в бэкапы</button>
          </div>
        `).join('');
        box.querySelectorAll('[data-dl-arc]').forEach((btn) => {
          btn.addEventListener('click', () => {
            btn.disabled = true;
            btn.textContent = 'Загрузка...';
            postNative('downloadArchiveEntry', { entry: entries[Number(btn.dataset.dlArc)] });
          });
        });
        break;
      }

      case 'remoteArchiveError':
        state.busyArchive = false;
        $('btn-fetch-archive').disabled = false;
        $('btn-fetch-archive').textContent = 'Показать прошивки';
        $('archive-list').innerHTML = `<p class="empty-note">${esc(payload.message)}</p>`;
        break;

      case 'log':
        state.logs.push(payload);
        if (state.logs.length > 600) state.logs.shift();
        renderLogs();
        break;

      case 'sppTrace': {
        if (!payload) break;
        const idNum = Number(payload.id);
        const name = payload.name || SPP_MSG_NAMES[idNum] || `MSG_0x${idNum.toString(16).toUpperCase().padStart(2, '0')}`;
        const entry = {
          time: payload.time || '',
          dir: payload.dir || 'rx',
          id: idNum,
          idHex: payload.idHex || `0x${idNum.toString(16).toUpperCase().padStart(2, '0')}`,
          name,
          isResponse: Boolean(payload.isResponse),
          len: Number(payload.len || 0),
          hex: payload.hex || '',
        };
        state.sppTrace.push(entry);
        if (state.sppTrace.length > 200) state.sppTrace.shift();
        if (entry.dir === 'rx') {
          state.sppRawLatest[`${entry.idHex}_${entry.name}`] = {
            time: entry.time,
            len: entry.len,
            hex: entry.hex,
          };
        }
        break;
      }

      case 'diagExported':
        if (payload && payload.ok) {
          showToast('success', payload.message || `Диагностика сохранена: ${payload.fileName}`);
        } else if (payload && payload.message) {
          showToast('error', payload.message);
        }
        break;

      case 'toast':
        if (payload.kind === 'error') {
          state.busyBackup = false;
          updatePipelineActions();
        }
        showToast(payload.kind, payload.message);
        break;
    }
  };

  // Connect Server-Sent Events stream when running inside Windows local app server
  if (!window.webkit?.messageHandlers?.bridge && !window.AndroidBridge && (location.protocol === 'http:' || location.protocol === 'https:')) {
    try {
      const es = new EventSource('/api/events');
      es.onmessage = (ev) => {
        try {
          const parsed = JSON.parse(ev.data);
          window.__onNativeEvent(parsed);
        } catch (_) {}
      };
    } catch (_) {}
  }

  syncBuildOptionsUI();
  renderLogs();
  (() => {
    const v = new URLSearchParams(location.search).get('view');
    if (v && ['flash', 'backups', 'diagnostics', 'about'].includes(v)) {
      switchView(v);
    }
  })();
  postNative('ready');
})();
