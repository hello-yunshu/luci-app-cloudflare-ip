#!/usr/bin/env node
'use strict';
/*
 * Disposable visual regression gate. Uses an actual OpenWrt/uhttpd/rpcd/LuCI
 * container, and the pinned installed Aurora theme (not a CSS imitation).
 * This covers layout and initial view states; it is NOT a 51-point interaction
 * or physical-device test. Viewport 640 is not claimed as real 200% zoom.
 */
const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { chromium } = require('playwright');

const base = process.env.CFIP_UI_BASE || 'http://127.0.0.1:18080';
const container = process.env.CFIP_UI_CONTAINER || 'cfip-ui-gate';
const password = process.env.CFIP_UI_PASSWORD || 'cfip-gate';
const output = process.env.CFIP_VISUAL_OUT || path.join(process.cwd(), 'real-luci-visual-evidence');
const language = process.env.CFIP_UI_LANG || 'en';
const allPages = ['overview', 'settings', 'hosts', 'sources', 'intelligence', 'openclash', 'passwall', 'advanced', 'logs'];
const requestedPages = (process.env.CFIP_VISUAL_PAGES || '').split(',').map(name => name.trim()).filter(Boolean);
const pages = requestedPages.length ? allPages.filter(name => requestedPages.includes(name)) : allPages;
const scenario = process.env.CFIP_VISUAL_SCENARIO || 'default-installed-packages';
const themeSet = process.env.LUCI_UI_THEME_SET || 'all';
if (!['all', 'bootstrap-only'].includes(themeSet))
  throw new Error('Unsupported LUCI_UI_THEME_SET: ' + themeSet);
if (pages.length !== (requestedPages.length || allPages.length))
  throw new Error('CFIP_VISUAL_PAGES contains an unknown page: ' + requestedPages.join(','));
const optionalPages = new Set(['openclash', 'passwall']);
const expectedTitlesByLanguage = {
en: {
  overview: 'Overview', settings: 'Settings', hosts: 'Hosts', sources: 'Candidate Sources',
  intelligence: 'Rill Intelligence', openclash: 'OpenClash', passwall: 'PassWall',
  advanced: 'Advanced', logs: 'Logs & Records'
},
zh_cn: {
  overview: '概览', settings: '设置', hosts: 'Hosts', sources: '候选来源',
  intelligence: 'Rill 智能', openclash: 'OpenClash', passwall: 'PassWall',
  advanced: '高级', logs: '日志与记录'
}
};
const expectedTitles = expectedTitlesByLanguage[language];
if (!expectedTitles) throw new Error('Unsupported CFIP_UI_LANG: ' + language);
const commonWidths = [320, 360, 375, 390, 430, 640, 768, 1024, 1280, 1440, 1920];
const responsiveBreakpoints = [420, 600, 700, 768, 900, 1048, 1100, 1280, 1319];
const widths = [...new Set([
  ...commonWidths,
  ...responsiveBreakpoints.flatMap(width => [width - 1, width, width + 1])
])].sort((a, b) => a - b);
const shortViewports = [{ width: 320, height: 568 }, { width: 568, height: 320 }];
const allThemes = [
  { id: 'bootstrap-default-light', media: 'bootstrap', theme: 'bootstrap', colorScheme: 'light', darkMode: 'false' },
  { id: 'bootstrap-default-dark', media: 'bootstrap', theme: 'bootstrap', colorScheme: 'dark', darkMode: 'true' },
  { id: 'bootstrap-light', media: 'bootstrap', theme: 'bootstrap-light', colorScheme: 'light', darkMode: 'false' },
  { id: 'bootstrap-dark', media: 'bootstrap', theme: 'bootstrap-dark', colorScheme: 'dark', darkMode: 'true' },
  { id: 'aurora-light', media: 'aurora', theme: 'aurora', colorScheme: 'light', darkMode: 'false', auroraMode: 'light' },
  { id: 'aurora-dark', media: 'aurora', theme: 'aurora', colorScheme: 'dark', darkMode: 'true', auroraMode: 'dark' }
];
const themes = themeSet === 'bootstrap-only'
  ? allThemes.filter(theme => theme.media !== 'aurora')
  : allThemes;
const report = {
  schemaVersion: 1,
  sha: process.env.GITHUB_SHA || process.env.CFIP_UI_SHA || 'unknown',
  environment: 'real OpenWrt 24.10.8 rootfs with uhttpd/rpcd/LuCI; Chromium Playwright',
  method: `initial views, common widths and adjacent values for CSS breakpoints, short portrait and landscape viewports, ${language} locale, theme set ${themeSet}`,
  themeSet,
  themes: themes.map(theme => theme.id),
  scenario,
  language,
  notCovered: ['real 200% browser zoom', 'complete 51-point interaction matrix', 'physical router', 'Material theme',
    ...(scenario === 'disposable-init-script-fixtures-installed-route-forms-only' ? [] : ['installed OpenClash and PassWall integration forms'])],
  pages, routeAliases: ['admin/services/cf_ip -> overview'], widths, shortViewports, rows: [], errors: []
};
fs.mkdirSync(output, { recursive: true });

function shell(script) {
  return execFileSync('docker', ['exec', container, 'sh', '-c', script], { encoding: 'utf8' }).trim();
}
async function login(page) {
  await page.goto(base + '/cgi-bin/luci/', { waitUntil: 'domcontentloaded' });
  const user = page.locator('input[name="luci_username"]');
  if (await user.count()) {
    await user.fill('root');
    await page.locator('input[name="luci_password"]').fill(password);
    const submit = page.locator('button[type="submit"], input[type="submit"], button:has-text("Log in"), button:has-text("Login")').first();
    if (await submit.count()) await submit.click();
    else await page.locator('input[name="luci_password"]').press('Enter');
  }
  await page.waitForTimeout(1300);
  if (await page.locator('input[name="luci_password"]').count()) throw new Error('LuCI login failed');
}
async function measure(page, theme) {
  return page.evaluate(media => {
    const root = document.documentElement;
    const main = document.querySelector('#maincontent');
    const text = main ? (main.innerText || '').trim() : '';
    const overviewTables = main && location.pathname.endsWith('/overview')
      ? Array.from(main.querySelectorAll('.cfi-dashboard .cbi-section table.table')) : [];
    const overviewNativeRows = !location.pathname.endsWith('/overview') || (
      overviewTables.length >= 2 && overviewTables.every(table =>
        Array.from(table.querySelectorAll('tr')).every(row =>
          row.classList.contains('tr') &&
          row.querySelector('th') && row.querySelector('th').classList.contains('th') &&
          row.querySelector('td') && row.querySelector('td').classList.contains('td')))
    );
    const overviewLabels = Array.from(document.querySelectorAll('.cfi-dashboard th.cfi-overview-label'));
    const overviewControlSection = location.pathname.endsWith('/overview') && main
      ? main.querySelector('.cfi-overview-control-section') : null;
    const overviewStatsGrid = location.pathname.endsWith('/overview') && main
      ? main.querySelector('.cfi-stats-grid') : null;
    const overviewStatusBanner = overviewStatsGrid && overviewStatsGrid.previousElementSibling;
    const overviewFirstStatValue = overviewStatsGrid && overviewStatsGrid.querySelector('.cfi-stat-value');
    const overviewStatLabels = overviewStatsGrid ? Array.from(overviewStatsGrid.querySelectorAll('.cfi-stat-label')) : [];
    const overviewLastStatLabel = overviewStatLabels.length ? overviewStatLabels[overviewStatLabels.length - 1] : null;
    const visibleTextRect = (element, edge) => {
      if (!element) return null;
      const range = document.createRange();
      range.selectNodeContents(element);
      const rects = Array.from(range.getClientRects());
      if (!rects.length) return null;
      const rect = edge === 'bottom' ? rects[rects.length - 1] : rects[0];
      return edge === 'bottom' ? rect.bottom : rect.top;
    };
    const overviewControlHeading = overviewControlSection && overviewControlSection.querySelector('h3');
    const overviewStatsVisibleTopGap = overviewStatusBanner && overviewFirstStatValue
      ? Math.round(visibleTextRect(overviewFirstStatValue, 'top') - overviewStatusBanner.getBoundingClientRect().bottom) : null;
    const overviewStatsVisibleBottomGap = overviewLastStatLabel && overviewControlHeading
      ? Math.round(visibleTextRect(overviewControlHeading, 'top') - visibleTextRect(overviewLastStatLabel, 'bottom')) : null;
    const overviewStatsVisibleGapDelta = overviewStatsVisibleTopGap == null || overviewStatsVisibleBottomGap == null
      ? null : Math.abs(overviewStatsVisibleTopGap - overviewStatsVisibleBottomGap);
    const overviewControlNext = overviewControlSection && overviewControlSection.nextElementSibling;
    const overviewControlGap = overviewControlSection && overviewControlNext
      ? Math.round(overviewControlNext.getBoundingClientRect().top - overviewControlSection.getBoundingClientRect().bottom) : null;
    const envBadgesIntact = Array.from((main && main.querySelectorAll('.cfi-env-table .label')) || []).every(badge => {
      const range = document.createRange();
      range.selectNodeContents(badge);
      return range.getClientRects().length <= 1;
    });
    const ipHistoryTable = document.querySelector('.cfi-table-scroll > table.table');
    const ipHistoryHeader = ipHistoryTable && ipHistoryTable.querySelector('thead > tr');
    const customSourcesTable = main && main.querySelector('#cbi-cf_ip-source table.cfi-custom-sources-table');
    const customSourcesSection = customSourcesTable && customSourcesTable.closest('#cbi-cf_ip-source');
    const customSourcesEmptyState = customSourcesSection && customSourcesSection.querySelector('#cfi-custom-sources-empty');
    const customSourcesSectionStyle = customSourcesSection && getComputedStyle(customSourcesSection);
    const customSourcesContentWidth = customSourcesSection && customSourcesSectionStyle
      ? customSourcesSection.clientWidth - parseFloat(customSourcesSectionStyle.paddingLeft || 0) - parseFloat(customSourcesSectionStyle.paddingRight || 0) : null;
    const customSourcesEmptyStateWidthRatio = customSourcesEmptyState && customSourcesContentWidth > 0
      ? Math.round(customSourcesEmptyState.getBoundingClientRect().width / customSourcesContentWidth * 100) / 100 : null;
    const diagnosticsSection = location.pathname.endsWith('/logs') && main && main.querySelector('#cfi-rill-diagnostics');
    const diagnosticsHeading = diagnosticsSection && diagnosticsSection.querySelector('h3');
    const diagnosticsContent = diagnosticsSection && diagnosticsSection.querySelector('.cfi-rill-diagnostics-content');
    const diagnosticsJson = diagnosticsContent && diagnosticsContent.querySelector('.cfi-log-pre');
    const diagnosticsError = diagnosticsContent && diagnosticsContent.querySelector('[role="alert"]');
    const diagnosticsLoaded = !!(diagnosticsContent && !diagnosticsContent.hidden && (diagnosticsJson || diagnosticsError));
    const logControls = location.pathname.endsWith('/logs') && main && main.querySelector('.cfi-log-controls');
    const logOutput = location.pathname.endsWith('/logs') && main && main.querySelector('#log-area');
    const hostsPage = location.pathname.endsWith('/hosts');
    const hostsDomainInput = hostsPage && main && main.querySelector('#cfi-hosts-domains');
    const hostsIpCount = hostsPage && main && main.querySelector('#cfi-hosts-ip-count');
    const hostsActions = hostsPage && main && main.querySelectorAll('.cbi-page-actions');
    const hostsButtons = hostsPage && main ? Array.from(main.querySelectorAll('.cbi-page-actions button')).map(button => button.textContent.trim()) : [];
    const hostsSyncButton = hostsPage && main && main.querySelector('.cfi-hosts-sync-button');
    const hostsSyncTextFits = !!(hostsSyncButton && (() => {
      const buttonRect = hostsSyncButton.getBoundingClientRect();
      const range = document.createRange();
      range.selectNodeContents(hostsSyncButton);
      const textRects = Array.from(range.getClientRects());
      return buttonRect.width > 0 && buttonRect.height > 0 && textRects.length > 0 &&
        textRects.every(rect => rect.left >= buttonRect.left - 1 && rect.right <= buttonRect.right + 1 &&
          rect.top >= buttonRect.top - 1 && rect.bottom <= buttonRect.bottom + 1) &&
        buttonRect.left >= -1 && buttonRect.right <= innerWidth + 1;
    })());
    const diagnosticsSectionGap = diagnosticsHeading && diagnosticsContent
      ? Math.round(diagnosticsContent.getBoundingClientRect().top - diagnosticsHeading.getBoundingClientRect().bottom) : null;
    const logControlsGap = logControls && logOutput
      ? Math.round(logOutput.getBoundingClientRect().top - logControls.getBoundingClientRect().bottom) : null;
    const intelligenceCopyGaps = location.pathname.endsWith('/intelligence') && main
      ? Array.from(main.querySelectorAll('.cfi-intel-copy'))
          .filter(button => button.getClientRects().length > 0)
          .map(button => {
            let previous = button.previousElementSibling;
            while (previous && previous.getClientRects().length === 0)
              previous = previous.previousElementSibling;
            return previous ? Math.round(button.getBoundingClientRect().top - previous.getBoundingClientRect().bottom) : null;
          }).filter(gap => gap != null) : [];
    const intelligenceCopyGap = intelligenceCopyGaps.length ? Math.min(...intelligenceCopyGaps) : null;
    const openclashActionGaps = location.pathname.endsWith('/openclash')
      ? Array.from(document.querySelectorAll('#oc-backups-section .cfi-table-actions')).flatMap(group => {
          const buttons = Array.from(group.querySelectorAll('button')).filter(button => button.getClientRects().length > 0);
          return buttons.slice(1).map((button, index) => {
            const previous = buttons[index].getBoundingClientRect();
            const current = button.getBoundingClientRect();
            return Math.abs(current.top - previous.top) <= 1
              ? Math.round(current.left - previous.right)
              : Math.round(current.top - previous.bottom);
          });
        }) : [];
    const openclashActionGapMin = openclashActionGaps.length ? Math.min(...openclashActionGaps) : null;
    const ipHistoryNativeHeader = !location.pathname.endsWith('/logs') || !!(
      ipHistoryTable && ipHistoryHeader &&
      ipHistoryHeader.classList.contains('tr') &&
      ipHistoryHeader.classList.contains('table-titles') &&
      Array.from(ipHistoryHeader.querySelectorAll('th')).every(cell => cell.classList.contains('th'))
    );
    const tabMenu = document.querySelector('#tabmenu');
    const activeTab = tabMenu && tabMenu.querySelector('.active a, a.active, a[aria-current="page"]');
    const activeTabRect = activeTab && activeTab.getBoundingClientRect();
    const tabLinkMetrics = Array.from((tabMenu && tabMenu.querySelectorAll('a')) || []).map(a => {
      const rect = a.getBoundingClientRect();
      return { text: a.textContent.trim(), visible: rect.width > 0 && rect.height > 0 && rect.left >= -1 && rect.right <= innerWidth + 1 };
    });
    const links = Array.from(document.querySelectorAll('link[href],script[src]'));
    const themeLoaded = links.some(el => ((el.href || el.src || '')).includes('/luci-static/' + media + '/'));
    const footer = document.querySelector('.ys-tool-footer');
    const footerMark = footer && footer.querySelector('.ys-tool-footer-mark');
    const footerSocial = footer && footer.querySelector('.ys-tool-footer-link.github');
    const footerLabel = footerSocial && footerSocial.querySelector('.ys-tool-footer-link-label');
    const footerCssFresh = links.some(el => (el.href || '').includes('cloudflare-ip.css') && (el.href || '').includes('ui=cfi-native-hosts-footer-2'));
    const openclashBackupHeaderVisible = location.pathname.endsWith('/openclash') &&
      !!document.querySelector('.cfi-openclash-backup-table > thead') &&
      getComputedStyle(document.querySelector('.cfi-openclash-backup-table > thead')).display !== 'none';
    const openclashBackupsRendered = !location.pathname.endsWith('/openclash') ||
      !!(document.querySelector('#oc-backups-section') && document.querySelector('#oc-backups-section').children.length > 2);
    const footerMarkHeight = footerMark ? footerMark.getBoundingClientRect().height : null;
    const footerSocialRect = footerSocial && footerSocial.getBoundingClientRect();
    const footerLabelRect = footerLabel && footerLabel.getBoundingClientRect();
    const footerSocialBg = footerSocial && getComputedStyle(footerSocial, '::before');
    const footerMatchesPm = !!(footerMarkHeight && footerSocialRect && footerLabelRect && footerSocialBg &&
      Math.abs(parseFloat(footerSocialBg.height) - footerMarkHeight) <= 1 &&
      footerSocialBg.left === '0px' && footerSocialBg.right === '0px' &&
      footerSocialBg.backgroundColor !== 'rgba(0, 0, 0, 0)' &&
      getComputedStyle(footerSocial).backgroundColor === 'rgba(0, 0, 0, 0)' &&
      footerLabelRect.left >= footerSocialRect.left && footerLabelRect.right <= footerSocialRect.right + 1);
    const truncated = Array.from((main || document).querySelectorAll('*'))
      .filter(el => {
        // Native input/textarea scrollWidth includes their internal editing area.
        // It is not a visible text-node truncation signal; assess input hitbox separately.
        if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') return false;
        // The compact source-status table keeps its column headings in the
        // accessibility tree while visually clipping them; LuCI renders each
        // stacked mobile cell with its own data-title label.
        if (el.closest('.cfi-source-status-table > thead')) return false;
        const css = getComputedStyle(el);
        return css.whiteSpace === 'nowrap' &&
          el.clientWidth > 0 && el.scrollWidth > el.clientWidth + 2 &&
          !el.closest('.cbi-dropdown') && !el.closest('#tabmenu');
      })
      .slice(0, 8).map(el => ({
        tag: el.tagName,
        className: String(el.className).slice(0, 90),
        text: (el.innerText || '').trim().slice(0, 90)
      }));
    return {
      width: innerWidth,
      height: innerHeight,
      scrollWidth: root.scrollWidth,
      overflow: root.scrollWidth > innerWidth + 1,
      mainLength: text.length,
      loading: /Loading view|加载视图/.test(text),
      hasMain: !!main,
      themeLoaded,
      footerCssFresh,
      footerMatchesPm,
      darkMode: root.getAttribute('data-darkmode'),
      overviewNativeRows,
      overviewControlGap,
      overviewStatsVisibleTopGap,
      overviewStatsVisibleBottomGap,
      overviewStatsVisibleGapDelta,
      overviewLabelCount: overviewLabels.length,
      ipHistoryNativeHeader,
      customSourcesEmptyStateWidthRatio,
      diagnosticsSectionGap,
      diagnosticsLoaded,
      logControlsGap,
      hostsDomainInput: !!hostsDomainInput,
      hostsIpCount: !!hostsIpCount,
      hostsActionBars: hostsActions ? hostsActions.length : 0,
      hostsButtons,
      hostsSyncTextFits,
      intelligenceCopyGap,
      openclashActionGapMin,
      openclashBackupHeaderVisible,
      openclashBackupsRendered,
      envBadgesIntact,
      overviewLabelSeparator: overviewLabels.length ? getComputedStyle(overviewLabels[0], '::after').content : null,
      overviewLabelGap: overviewLabels.length ? parseFloat(getComputedStyle(overviewLabels[0], '::after').marginRight) : null,
      overviewDuplicatedMobileLabels: overviewLabels.reduce((count, label) => count + (label.nextElementSibling && label.nextElementSibling.hasAttribute('data-title') ? 1 : 0), 0),
      activeTabText: activeTab ? activeTab.textContent.trim() : null,
      activeTabVisible: activeTab ? activeTabRect.left >= -1 && activeTabRect.right <= innerWidth + 1 : false,
      truncated,
      tabLinks: tabLinkMetrics.length,
      visibleTabLinks: tabLinkMetrics.filter(link => link.visible).length,
      tabLinkMetrics
    };
  }, theme.media);
}
async function activateDeferredSections(page, name, integrationInstalled) {
  if (name === 'logs') {
    await page.locator('#cfi-rill-diagnostics').scrollIntoViewIfNeeded();
    await page.waitForFunction(() => {
      const content = document.querySelector('#cfi-rill-diagnostics .cfi-rill-diagnostics-content');
      return content && !content.hidden && (content.querySelector('.cfi-log-pre') || content.querySelector('[role="alert"]'));
    }, null, { timeout: 15000 });
  } else if (name === 'openclash' && integrationInstalled) {
    await page.locator('#oc-backups-section').scrollIntoViewIfNeeded();
    await page.waitForFunction(() => {
      const section = document.querySelector('#oc-backups-section');
      return section && section.children.length > 2;
    }, null, { timeout: 15000 });
  }
  if (name === 'logs' || name === 'openclash') {
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.waitForTimeout(50);
  }
}
function write() {
  fs.writeFileSync(path.join(output, 'report.json'), JSON.stringify(report, null, 2) + '\n');
}
(async () => {
  const browser = await chromium.launch({ headless: true, executablePath: process.env.PLAYWRIGHT_EXECUTABLE || undefined });
report.browser = { version: browser.version(), playwrightVersion: require('playwright/package.json').version };
  try {
    for (const theme of themes) {
      shell("uci set luci.main.mediaurlbase='/luci-static/" + theme.media + "'; uci set luci.main.theme='" + theme.theme + "'; uci commit luci; rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache*; /etc/init.d/uhttpd restart >/dev/null 2>&1");
      await new Promise(resolve => setTimeout(resolve, 1200));
      const context = await browser.newContext({ viewport: { width: 1280, height: 900 }, colorScheme: theme.colorScheme });
      if (theme.auroraMode) await context.addInitScript(mode => localStorage.setItem('aurora.theme', mode), theme.auroraMode);
      const page = await context.newPage();
      try {
        await login(page);
        for (const width of widths) {
          await page.setViewportSize({ width, height: 900 });
          for (const name of pages) {
            const consoleErrors = [];
            const listener = message => { if (message.type() === 'error') consoleErrors.push(message.text()); };
            const exception = error => consoleErrors.push('PAGE_ERROR ' + error.message);
            page.on('console', listener);
            page.on('pageerror', exception);
            const integrationInstalled = optionalPages.has(name)
              ? shell("if [ -x /etc/init.d/" + name + " ]; then printf yes; else printf no; fi") === 'yes'
              : null;
            let metrics = null;
            let navigationError = null;
            let routeIdentity = null;
            let screenshotFile = path.join(output, theme.id + '-' + width + '-' + name + '.png');
            try {
              await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/' + name, { waitUntil: 'domcontentloaded', timeout: 30000 });
              await page.waitForFunction(() => {
                const m = document.querySelector('#maincontent');
                return m && m.innerText.trim().length > 20 && !/Loading view|加载视图/.test(m.innerText);
              }, null, { timeout: 20000 });
              await page.waitForTimeout(550);
              await activateDeferredSections(page, name, integrationInstalled);
              routeIdentity = await page.evaluate(() => {
                const main = document.querySelector('#maincontent');
                const links = Array.from((main || document).querySelectorAll('a[href]'));
                const path = location.pathname.replace(/\/+$/, '');
                const registered = links.some(link => {
                  try { return new URL(link.href, location.href).pathname.replace(/\/+$/, '') === path; }
                  catch (_) { return false; }
                });
                const heading = main && main.querySelector('.view h2, h2[name="content"], h2');
                return { registered, heading: heading ? heading.textContent.trim() : '', url: path };
              });
              metrics = await measure(page, theme);
              const absentOptionalRoute = optionalPages.has(name) && integrationInstalled === false &&
                !routeIdentity.registered && routeIdentity.heading === expectedTitles.overview;
              if (absentOptionalRoute)
                screenshotFile = path.join(output, theme.id + '-' + width + '-' + name + '-route-unavailable.png');
              await page.screenshot({ path: screenshotFile, fullPage: true, animations: 'disabled' });
            } catch (error) {
              navigationError = error.message;
            } finally {
              page.off('console', listener);
              page.off('pageerror', exception);
            }
            const failures = [];
            if (navigationError) failures.push('navigation-or-render: ' + navigationError);
            const absentOptionalRoute = routeIdentity && optionalPages.has(name) && integrationInstalled === false &&
              !routeIdentity.registered && routeIdentity.heading === expectedTitles.overview;
            if (routeIdentity && !absentOptionalRoute) {
              if (!routeIdentity.registered) failures.push('route-not-registered');
              if (routeIdentity.heading !== expectedTitles[name]) failures.push('wrong-view-heading: ' + routeIdentity.heading);
            }
            if (metrics) {
              if (!metrics.hasMain || metrics.mainLength < 20 || metrics.loading) failures.push('blank-or-loading-view');
              if (!metrics.themeLoaded) failures.push('theme-assets-not-loaded');
              if (!metrics.footerCssFresh || !metrics.footerMatchesPm) failures.push('footer-not-matched-to-performance-manager');
              if (metrics.overflow) failures.push('horizontal-overflow');
              if (metrics.truncated.length) failures.push('truncated-non-dropdown-text');
              if (!metrics.activeTabVisible) failures.push('active-tab-outside-visible-strip');
              if (metrics.visibleTabLinks !== metrics.tabLinks) failures.push('route-tabs-clipped-or-hidden');
              if (name === 'overview' && !metrics.envBadgesIntact) failures.push('environment-badge-wrapped');
              if (name === 'overview' && !metrics.overviewNativeRows) failures.push('overview-tables-missing-native-luci-row-classes');
              if (name === 'overview' && (metrics.overviewControlGap == null || metrics.overviewControlGap < 16))
                failures.push('overview-controls-and-service-information-too-close');
              if (name === 'sources' && (!metrics.customSourcesEmptyStateWidthRatio || metrics.customSourcesEmptyStateWidthRatio < 0.9))
                failures.push('custom-sources-empty-state-does-not-span-table');
              if (name === 'hosts' && (!metrics.hostsDomainInput || !metrics.hostsIpCount || metrics.hostsActionBars !== 1 || !metrics.hostsButtons.some(button => /Save|保存/.test(button)) || !metrics.hostsButtons.some(button => /Reset|重置/.test(button))))
                failures.push('hosts-controls-or-single-action-bar-missing');
              if (name === 'hosts' && !metrics.hostsSyncTextFits) failures.push('hosts-sync-button-text-clipped');
              if (name === 'logs' && !metrics.diagnosticsLoaded) failures.push('rill-diagnostics-not-loaded-after-section-activation');
              if (name === 'logs' && (metrics.diagnosticsSectionGap == null || metrics.diagnosticsSectionGap < 12)) failures.push('diagnostics-heading-and-content-too-close');
              if (name === 'openclash' && integrationInstalled && routeIdentity.registered && !metrics.openclashBackupsRendered)
                failures.push('openclash-backup-list-not-rendered-after-section-activation');
              if (metrics.darkMode !== theme.darkMode)
                failures.push('theme-dark-mode-mismatch: expected ' + theme.darkMode + ', got ' + metrics.darkMode);
              if (name === 'overview' && width <= 600) {
                if (metrics.overviewLabelSeparator !== '":"') failures.push('overview-mobile-label-separator-missing');
                if (!(metrics.overviewLabelGap >= 2)) failures.push('overview-mobile-label-gap-missing');
                if (metrics.overviewDuplicatedMobileLabels) failures.push('overview-mobile-duplicate-labels');
              }
            }
            if (consoleErrors.length) failures.push('console-errors');
            const result = failures.length ? 'FAIL' : (absentOptionalRoute ? 'N/A' : 'PASS');
            const row = {
              theme: theme.id, language, width, page: name, result, failures, metrics, routeIdentity,
              integrationInstalled,
              screenshot: path.basename(screenshotFile),
              nAReason: absentOptionalRoute ? 'Optional LuCI route is not registered because its proxy integration is not installed; the direct URL falls back to Overview.' : undefined,
              consoleErrors: consoleErrors.slice(0, 6)
            };
            report.rows.push(row);
            if (failures.length) report.errors.push({ theme: theme.id, width, page: name, failures, navigationError, consoleErrors: consoleErrors.slice(0, 6) });
            console.log(row.result + ' ' + theme.id + ' ' + width + ' ' + name + (failures.length ? ' -- ' + failures.join(', ') : (absentOptionalRoute ? ' -- optional route not registered' : '')));
            write();
          }
        }
        for (const viewport of shortViewports) {
          await page.setViewportSize(viewport);
          for (const name of pages) {
            const consoleErrors = [];
            const listener = message => { if (message.type() === 'error') consoleErrors.push(message.text()); };
            const exception = error => consoleErrors.push('PAGE_ERROR ' + error.message);
            page.on('console', listener);
            page.on('pageerror', exception);
            const integrationInstalled = optionalPages.has(name)
              ? shell("if [ -x /etc/init.d/" + name + " ]; then printf yes; else printf no; fi") === 'yes'
              : null;
            let metrics = null;
            let navigationError = null;
            let routeIdentity = null;
            let viewportScreenshotFile = null;
            let screenshotFile = path.join(output, theme.id + '-' + viewport.width + 'x' + viewport.height + '-' + name + '.png');
            try {
              await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip/' + name, { waitUntil: 'domcontentloaded', timeout: 30000 });
              await page.waitForFunction(() => {
                const m = document.querySelector('#maincontent');
                return m && m.innerText.trim().length > 20 && !/Loading view|加载视图/.test(m.innerText);
              }, null, { timeout: 20000 });
              await page.waitForTimeout(550);
              await activateDeferredSections(page, name, integrationInstalled);
              routeIdentity = await page.evaluate(() => {
                const main = document.querySelector('#maincontent');
                const links = Array.from((main || document).querySelectorAll('a[href]'));
                const path = location.pathname.replace(/\/+$/, '');
                const registered = links.some(link => {
                  try { return new URL(link.href, location.href).pathname.replace(/\/+$/, '') === path; }
                  catch (_) { return false; }
                });
                const heading = main && main.querySelector('.view h2, h2[name="content"], h2');
                return { registered, heading: heading ? heading.textContent.trim() : '', url: path };
              });
              metrics = await measure(page, theme);
              const absentOptionalRoute = optionalPages.has(name) && integrationInstalled === false &&
                !routeIdentity.registered && routeIdentity.heading === expectedTitles.overview;
              if (absentOptionalRoute)
                screenshotFile = path.join(output, theme.id + '-' + viewport.width + 'x' + viewport.height + '-' + name + '-route-unavailable.png');
              await page.screenshot({ path: screenshotFile, fullPage: true, animations: 'disabled' });
              viewportScreenshotFile = screenshotFile.replace(/\.png$/, '-viewport.png');
              await page.screenshot({ path: viewportScreenshotFile, fullPage: false, animations: 'disabled' });
            } catch (error) {
              navigationError = error.message;
            } finally {
              page.off('console', listener);
              page.off('pageerror', exception);
            }
            const failures = [];
            if (navigationError) failures.push('navigation-or-render: ' + navigationError);
            const absentOptionalRoute = routeIdentity && optionalPages.has(name) && integrationInstalled === false &&
              !routeIdentity.registered && routeIdentity.heading === expectedTitles.overview;
            if (routeIdentity && !absentOptionalRoute) {
              if (!routeIdentity.registered) failures.push('route-not-registered');
              if (routeIdentity.heading !== expectedTitles[name]) failures.push('wrong-view-heading: ' + routeIdentity.heading);
            }
            if (metrics) {
              if (!metrics.hasMain || metrics.mainLength < 20 || metrics.loading) failures.push('blank-or-loading-view');
              if (!metrics.themeLoaded) failures.push('theme-assets-not-loaded');
              if (metrics.overflow) failures.push('horizontal-overflow');
              if (metrics.truncated.length) failures.push('truncated-non-dropdown-text');
              if (!metrics.activeTabVisible) failures.push('active-tab-outside-visible-strip');
              if (name === 'logs' && !metrics.ipHistoryNativeHeader) failures.push('ip-history-header-missing-native-luci-classes');
              if (name === 'logs' && !metrics.diagnosticsLoaded) failures.push('rill-diagnostics-not-loaded-after-section-activation');
              if (name === 'logs' && (metrics.diagnosticsSectionGap == null || metrics.diagnosticsSectionGap < 12)) failures.push('diagnostics-heading-and-content-too-close');
              if (name === 'logs' && (metrics.logControlsGap == null || metrics.logControlsGap < 12)) failures.push('log-controls-and-output-too-close');
              if (name === 'intelligence' && metrics.intelligenceCopyGap != null && metrics.intelligenceCopyGap < 8) failures.push('copy-button-too-close-to-previous-row');
              if (name === 'openclash' && metrics.openclashActionGapMin != null && metrics.openclashActionGapMin < 6) failures.push('openclash-row-actions-too-close');
              if (name === 'openclash' && integrationInstalled && routeIdentity.registered && !metrics.openclashBackupsRendered)
                failures.push('openclash-backup-list-not-rendered-after-section-activation');
              if (name === 'openclash' && viewport.width <= 600 && metrics.openclashBackupHeaderVisible) failures.push('openclash-mobile-table-header-collides-with-stacked-cell-labels');
              if (name === 'overview' && !metrics.envBadgesIntact) failures.push('environment-badge-wrapped');
              if (name === 'overview' && !metrics.overviewNativeRows) failures.push('overview-tables-missing-native-luci-row-classes');
              if (name === 'sources' && (!metrics.customSourcesEmptyStateWidthRatio || metrics.customSourcesEmptyStateWidthRatio < 0.9))
                failures.push('custom-sources-empty-state-does-not-span-table');
              if (name === 'hosts' && (!metrics.hostsDomainInput || !metrics.hostsIpCount || metrics.hostsActionBars !== 1 || !metrics.hostsButtons.some(button => /Save|保存/.test(button)) || !metrics.hostsButtons.some(button => /Reset|重置/.test(button))))
                failures.push('hosts-controls-or-single-action-bar-missing');
              if (name === 'hosts' && !metrics.hostsSyncTextFits) failures.push('hosts-sync-button-text-clipped');
              if (metrics.darkMode !== theme.darkMode)
                failures.push('theme-dark-mode-mismatch: expected ' + theme.darkMode + ', got ' + metrics.darkMode);
            }
            if (consoleErrors.length) failures.push('console-errors');
            const result = failures.length ? 'FAIL' : (absentOptionalRoute ? 'N/A' : 'PASS');
            const row = {
              theme: theme.id, language, width: viewport.width, height: viewport.height, page: name,
              result, failures, metrics, routeIdentity, integrationInstalled,
              screenshot: path.basename(screenshotFile),
              viewportScreenshot: viewportScreenshotFile ? path.basename(viewportScreenshotFile) : undefined,
              nAReason: absentOptionalRoute ? 'Optional LuCI route is not registered because its proxy integration is not installed; the direct URL falls back to Overview.' : undefined,
              consoleErrors: consoleErrors.slice(0, 6)
            };
            report.rows.push(row);
            if (failures.length) report.errors.push({ theme: theme.id, width: viewport.width, height: viewport.height, page: name, failures, navigationError, consoleErrors: consoleErrors.slice(0, 6) });
            console.log(row.result + ' ' + theme.id + ' ' + viewport.width + 'x' + viewport.height + ' ' + name + (failures.length ? ' -- ' + failures.join(', ') : (absentOptionalRoute ? ' -- optional route not registered' : '')));
            write();
          }
        }
        const aliasWidth = 1280;
        await page.setViewportSize({ width: aliasWidth, height: 900 });
        let aliasError = null;
        let aliasHeading = '';
        let aliasMetrics = null;
        const aliasScreenshot = path.join(output, theme.id + '-' + aliasWidth + '-root-alias.png');
        try {
          await page.goto(base + '/cgi-bin/luci/admin/services/cf_ip', { waitUntil: 'domcontentloaded', timeout: 30000 });
          await page.waitForFunction(() => {
            const m = document.querySelector('#maincontent');
            return m && m.innerText.trim().length > 20 && !/Loading view|加载视图/.test(m.innerText);
          }, null, { timeout: 20000 });
          await page.waitForTimeout(550);
          aliasHeading = await page.locator('#maincontent h2').first().textContent().then(value => value.trim());
          aliasMetrics = await measure(page, theme);
          await page.screenshot({ path: aliasScreenshot, fullPage: true, animations: 'disabled' });
        } catch (error) {
          aliasError = error.message;
        }
        const aliasFailures = [];
        if (aliasError) aliasFailures.push('navigation-or-render: ' + aliasError);
        if (aliasHeading !== expectedTitles.overview) aliasFailures.push('root-alias-not-overview: ' + aliasHeading);
        if (!aliasMetrics || !aliasMetrics.hasMain || aliasMetrics.overflow || !aliasMetrics.activeTabVisible)
          aliasFailures.push('root-alias-layout-check-failed');
        if (aliasMetrics && aliasMetrics.darkMode !== theme.darkMode)
          aliasFailures.push('theme-dark-mode-mismatch: expected ' + theme.darkMode + ', got ' + aliasMetrics.darkMode);
        const aliasRow = {
          theme: theme.id, language, width: aliasWidth, page: 'root-alias',
          route: 'admin/services/cf_ip', expectedView: 'overview', heading: aliasHeading,
          result: aliasFailures.length ? 'FAIL' : 'PASS', failures: aliasFailures,
          metrics: aliasMetrics, screenshot: path.basename(aliasScreenshot), navigationError: aliasError
        };
        report.rows.push(aliasRow);
        if (aliasFailures.length) report.errors.push({ theme: theme.id, width: aliasWidth, page: 'root-alias', failures: aliasFailures, navigationError: aliasError });
        console.log(aliasRow.result + ' ' + theme.id + ' ' + aliasWidth + ' root-alias' + (aliasFailures.length ? ' -- ' + aliasFailures.join(', ') : ''));
        write();
      } finally {
        await context.close();
      }
    }
  } finally {
    await browser.close();
    write();
  }
  const expected = themes.length * ((widths.length + shortViewports.length) * pages.length + 1);
  console.log('VISUAL_MATRIX ' + JSON.stringify({ themeSet, themes: themes.map(theme => theme.id), total: report.rows.length, expected, passed: report.rows.filter(r => r.result === 'PASS').length, notApplicable: report.rows.filter(r => r.result === 'N/A').length, failed: report.errors.length }));
  if (report.rows.length !== expected || report.errors.length) process.exitCode = 1;
})().catch(error => {
  report.errors.push({ fatal: error.stack || error.message });
  write();
  console.error('VISUAL_MATRIX_FATAL ' + (error.stack || error.message));
  process.exitCode = 1;
});
