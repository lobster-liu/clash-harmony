import { bundleManager, common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ClashConfigParserService, ParsedConfigSummary, ParsedProxyNode } from '../services/ClashConfigParserService';
import { ClipboardImportResult, ClipboardImportService } from '../services/ClipboardImportService';
import { CoreBridgeService, CoreBridgeState } from '../services/CoreBridgeService';
import { CoreService, CoreSummary } from '../services/CoreService';
import { ClashProfile, createEmptyProfileState, createRemoteProfile, formatProfileUpdatedAt, ProfileState } from '../models/Profile';
import {
  ConnectionInfo as ControllerConnectionInfo,
  ControllerStatus,
  ControllerTextResult,
  ALL_NODES_GROUP,
  leafTypeOf,
  MihomoControllerService,
  ProxyGroupInfo
} from '../services/MihomoControllerService';
import { FileImportResult, LocalFileImportService } from '../services/LocalFileImportService';
import { ProfileStore } from '../services/ProfileStore';
import { RuntimeConfigResult, RuntimeConfigService } from '../services/RuntimeConfigService';
import { SubscriptionService, SubscriptionUpdateResult } from '../services/SubscriptionService';
import {
  ProbeApplyResult,
  ProbeEntry,
  ProbeOptions,
  ProbeMergeResult,
  ProbeScanResult,
  SubscriptionProbeService
} from '../services/SubscriptionProbeService';
import {
  ConnectionInfo as PollerConnectionInfo,
  TrafficPollerService,
  TrafficSnapshot
} from '../services/TrafficPollerService';
import { VpnService } from '../services/VpnService';
import { TcpDelayTestService } from '../services/TcpDelayTestService';

interface NavItem {
  key: string;
  label: string;
  shortLabel: string;
}

interface ProxyNode {
  name: string;
  meta: string;
  delay: string;
  selected?: boolean;
  status?: string;
  server?: string;
  port?: number;
}

interface ReachableNode {
  name: string;
  delay: number;
}

interface ProxyDelayState {
  delay: string;
  status: string;
}

interface ProxyDelayUpdate {
  name: string;
  delay: string;
  status: string;
}

interface SpeedTestBlockedState {
  nodeDelay: string;
  nodeStatus: string;
  statusMessage: string;
  progress: string;
  summary: string;
}

interface RuntimeConnectionRow {
  id: string;
  target: string;
  chain: string;
  rule: string;
  upload: string;
  download: string;
}

interface RuntimeTunStatus {
  ready: boolean;
  message: string;
  raw: string;
  enabled: boolean;
  fileDescriptor: number;
  stack: string;
}

interface AppLogEntry {
  time: string;
  level: string;
  message: string;
}

const NAV_ITEMS: NavItem[] = [
  { key: 'home', label: '首页', shortLabel: 'H' },
  { key: 'proxies', label: '代理', shortLabel: 'P' },
  { key: 'profiles', label: '配置', shortLabel: 'C' },
  { key: 'diagnostics', label: '诊断', shortLabel: 'D' }
];
const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'ClashHarmonyIndex';
function readBundleVersionName(): string {
  try {
    const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    if (info && info.versionName && info.versionName.length > 0) {
      return info.versionName;
    }
  } catch (err) {
    return 'unknown';
  }
  return 'unknown';
}

const APP_VERSION_NAME: string = `v${readBundleVersionName()}`;
function formatUpdateStamp(): string {
  try {
    const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    const when: Date = new Date(info.updateTime);
    const pad: (value: number) => string = (value: number) => value < 10 ? `0${value}` : `${value}`;
    return `${when.getFullYear()}-${pad(when.getMonth() + 1)}-${pad(when.getDate())} ` +
      `${pad(when.getHours())}:${pad(when.getMinutes())}`;
  } catch (err) {
    return '';
  }
}

const APP_BUILD_UPDATED_AT: string = formatUpdateStamp();
const DELAY_TEST_TIMEOUT_MS: number = 4500;
const DELAY_TEST_URLS: string[] = [
  'https://cp.cloudflare.com/generate_204',
  'https://www.gstatic.com/generate_204',
  'http://connectivitycheck.platform.hicloud.com/generate_204'
];

const EMPTY_CORE_BRIDGE_STATE: CoreBridgeState = {
  running: false,
  tunFd: -1,
  nativeFd: -1,
  startCount: 0,
  stopCount: 0,
  controllerReady: false,
  controllerOnly: false,
  tunAttached: false,
  supportsControllerOnly: false,
  supportsTunAttach: false,
  realConnectionReady: false,
  configPath: '',
  coreMode: 'idle',
  adapterMode: 'unloaded',
  adapterKind: 'unknown',
  adapterInfo: '',
  adapterLoadError: '',
  adapterVersion: '',
  controllerVersion: '',
  version: '',
  lastError: '',
  packetsRead: 0,
  packetsWritten: 0,
  bytesRead: 0,
  bytesWritten: 0,
  readErrors: 0,
  writeErrors: 0,
  forwarderActive: false
};

@Entry
@Component
struct Index {
  @State private currentTab: string = 'home';
  @State private showSettings: boolean = false;
  @State private profileState: ProfileState = createEmptyProfileState();
  @State private summary: CoreSummary = CoreService.createSummary(createEmptyProfileState(), false);
  @State private vpnActionText: string = '连接';
  @State private showImportPanel: boolean = false;
  @State private importUrl: string = '';
  @State private importName: string = '';
  @State private statusMessage: string = '请先导入或启用一个配置';
  @State private runtimeConfigPath: string = '';
  @State private runtimeConfigInfo: string = '尚未生成运行配置';
  @State private proxyStatus: string = '当前配置尚未下载';
  @State private proxyNodes: ProxyNode[] = [];
  // 配置里真实的节点数（解析当前配置得到），与「当前策略组的成员数」区分开：
  // 策略组的成员可能是子策略组（例如 ☁️ cloudflare 的成员是 ♻️ 自动选择 / 🇭🇰 HK / 🇺🇸 US …），
  // 那时代理页的列表长度并不等于节点数。
  @State private profileNodeCount: number = 0;
  @State private proxySearchText: string = '';
  @State private proxyGroups: ProxyGroupInfo[] = [];
  @State private proxyGroupsSynced: boolean = false;
  @State private selectedProxyGroup: string = '';
  @State private pendingProxyGroup: string = '';
  @State private pendingProxyName: string = '';
  @State private isSpeedTesting: boolean = false;
  @State private speedTestProgress: string = '';
  @State private speedTestSummary: string = '';
  @State private diagSegment: string = '连接';
  @State private probeRunning: boolean = false;
  @State private probeStatus: string = '体检当前配置：用核心实测每个节点的连通性，把能用的节点收成一份新配置。';
  @State private probeProgress: string = '';
  // 0 表示"不设上限、全部测"。上千节点的订阅只有全测，才可能把能用的都捞出来；
  // 之前默认 300 会让后面的节点连测都没测就被丢掉。
  @State private probeLimit: number = 0;
  // 默认只要求 gstatic 204 通——这才是"节点能不能用"的最低标准。
  // 严格模式额外要求能连 GitHub raw，而那条线路在国内大多节点本来就通不了，
  // 开着它会把大量可用节点误判成不可用。
  @State private probeStrict: boolean = false;
  @State private oneClickRunning: boolean = false;
  @State private oneClickStatus: string = '';
  @State private exporting: boolean = false;
  @State private exportStatus: string = '';
  @State private mergingProfiles: boolean = false;
  @State private mergeStatus: string = '把所有配置里的节点合成一份，交给 ♻️ 自动选择 在全部节点里自动切换。';
  @State private importSegment: string = '订阅';
  @State private controllerStatus: ControllerStatus = {
    available: false,
    version: '',
    message: '尚未检查 controller',
    raw: ''
  };
  @State private coreBridgeState: CoreBridgeState = EMPTY_CORE_BRIDGE_STATE;
  @State private proxyMode: string = 'rule';
  @State private runtimeConnections: RuntimeConnectionRow[] = [];
  @State private rulesStatus: string = '尚未读取规则';
  @State private ruleLines: string[] = [];
  @State private dnsStatus: string = '尚未读取 DNS 配置';
  @State private dnsLines: string[] = [];
  @State private appLogs: AppLogEntry[] = [];
  @State private liveConnected: boolean = false;
  @State private liveUptime: string = '未连接';
  @State private liveDownloadSpeed: string = '0 KB/s';
  @State private liveUploadSpeed: string = '0 KB/s';
  @State private liveConnections: number = 0;
  @State private liveProfileName: string = '未选择配置';
  @State private liveProxyName: string = '未连接';
  @State private liveRuntimeConfigState: string = '未准备';
  @State private liveRefreshToken: number = 0;
  @State private vpnTunnelActive: boolean = false;
  @State private homeLastDownloadTotal: number = 0;
  @State private homeLastUploadTotal: number = 0;
  @State private homeLastActiveDownloadTotal: number = 0;
  @State private homeLastActiveUploadTotal: number = 0;
  @State private homeLastPollAt: number = 0;
  @State private homeTrafficBaselineReady: boolean = false;
  private connectedAt: number = 0;
  private lastToggleAt: number = 0;
  private toggling: boolean = false;
  private runtimePollTick: number = 0;
  private homeRefreshIntervalId: number | undefined = undefined;
  private homeRefreshInFlight: boolean = false;
  private homeRefreshFailures: number = 0;
  private proxyHealthCheckedAt: number = 0;
  private proxyHealthOk: boolean = false;
  private proxyHealthDelay: number = 0;
  private proxyHealthNode: string = '';
  private proxyDelayCache: Record<string, ProxyDelayState> = {};

  aboutToAppear(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'Index aboutToAppear, loading profiles');
    this.loadProfiles();
    this.startHomeRefreshLoop();
  }

  aboutToDisappear(): void {
    TrafficPollerService.stop();
    this.stopHomeRefreshLoop();
  }

  private async loadProfiles(): Promise<void> {
    const context = getContext(this) as common.Context;
    const state: ProfileState = await ProfileStore.load(context);
    this.runtimeConfigPath = RuntimeConfigService.getRuntimeConfigPath(context);
    this.applyProfileState(state);
    await this.cleanOrphanTunnelIfNeeded();
    await this.refreshProxyNodes(state);
    await this.resumeRuntimeIfControllerAvailable();
    hilog.info(LOG_DOMAIN, LOG_TAG, 'Profiles loaded: %{public}d items, currentUid=%{public}s',
      state.items.length, state.currentUid);
  }

  // 上一次进程被强杀/崩溃时，系统里可能留下 vpn-tun 隧道；它会把本应用的出网请求
  // 全部吞进隧道，表现为订阅下载 2300007、任何 URL 都连不上。
  private async cleanOrphanTunnelIfNeeded(): Promise<void> {
    if (this.isRuntimeConnected()) {
      return;
    }
    const cleared: boolean = await VpnService.clearOrphanTunnel();
    if (cleared) {
      const message: string = VpnService.tunnelPresent()
        ? '检测到残留 VPN 隧道且无法自动清理，请重启手机后再试'
        : '检测到残留 VPN 隧道，已自动清理';
      this.statusMessage = message;
      this.recordLog(VpnService.tunnelPresent() ? 'warn' : 'info', message);
    }
  }

  private async toggleVpn(): Promise<void> {
    this.toggling = true;
    hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn: start, state=%{public}s', this.summary.state);
    try {
      if (this.isRuntimeConnected()) {
        hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn: stopping');
        TrafficPollerService.stop();
        this.stopHomeRefreshLoop();
        this.runtimePollTick = 0;
        this.connectedAt = 0;
        this.vpnTunnelActive = false;
        this.resetHomeTrafficBaseline();
        this.clearProxyHealthState();
        this.runtimeConnections = [];
        this.clearControllerProxyGroups();
        this.coreBridgeState = CoreBridgeService.markControllerReady(false, '');
        await VpnService.stop();
        this.summary = CoreService.createSummary(this.profileState, false);
        this.vpnActionText = '连接';
        this.coreBridgeState = CoreBridgeService.getState();
        this.controllerStatus = { available: false, version: '', message: 'VPN 已停止', raw: '' };
        this.statusMessage = 'VPN 已停止';
        this.syncHomeRuntimeFields();
        this.recordLog('info', 'VPN 已停止，运行状态已清理');
        return;
      }

      if (this.profileState.currentUid.length === 0) {
        this.statusMessage = '请先在配置页导入并启用一个配置';
        this.currentTab = 'profiles';
        return;
      }

      const context = getContext(this) as common.Context;
      this.statusMessage = '正在准备运行配置...';
      const runtime: RuntimeConfigResult = await this.prepareRuntimeForConnection(context);
      if (!runtime.ok) {
        this.vpnTunnelActive = false;
        this.clearProxyHealthState();
        this.summary = CoreService.createSummary(this.profileState, false);
        this.statusMessage = runtime.message;
        hilog.error(LOG_DOMAIN, LOG_TAG, 'toggleVpn: runtime failed: %{public}s', runtime.message);
        return;
      }

      this.runtimeConfigPath = runtime.configPath;
      this.runtimeConfigInfo = `${runtime.profileName} · ${runtime.size}`;
      const restoreGroup: string = this.pendingProxyGroup.length > 0 ? this.pendingProxyGroup : this.selectedProxyGroup;
      const selectedNode: string = this.pendingProxyName.length > 0 ? this.pendingProxyName : this.getSelectedProxyNodeName();
      const restoreNode: string = selectedNode.length > 0 ? selectedNode : this.pendingProxyName;
      this.statusMessage = '正在释放本地测速核心，准备启动 VPN...';
      this.coreBridgeState = CoreBridgeService.stopCore();
      this.controllerStatus = { available: false, version: '', message: '本地测速核心已停止', raw: '' };
      await this.waitForUiUpdate(500);
      this.statusMessage = '正在启动 VPN...';

      hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn: calling VpnService.start');
      const started: boolean = await VpnService.start(runtime.configPath);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn: VpnService.start returned %{public}s', started ? 'true' : 'false');

      if (!started) {
        this.vpnTunnelActive = false;
        this.clearProxyHealthState();
        this.summary = CoreService.createSummary(this.profileState, false);
        this.statusMessage = 'VPN 启动失败：系统未建立隧道（请检查是否已允许「使用 VPN」后重试）';
        this.recordLog('warn', this.statusMessage);
        return;
      }

      this.statusMessage = 'VPN 已启动，等待核心...';
      this.coreBridgeState = CoreBridgeService.getState();
      hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn: waiting for controller');
      const controllerReady: ControllerStatus = await MihomoControllerService.waitForVersion(20, 700);
      this.controllerStatus = controllerReady;
      hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn: controller ready=%{public}s', controllerReady.available ? 'true' : 'false');

      if (!controllerReady.available) {
        TrafficPollerService.stop();
        this.stopHomeRefreshLoop();
        this.connectedAt = 0;
        this.vpnTunnelActive = false;
        this.resetHomeTrafficBaseline();
        this.clearProxyHealthState();
        this.clearControllerProxyGroups();
        this.coreBridgeState = CoreBridgeService.markControllerReady(false, '');
        await VpnService.stop();
        this.summary = CoreService.createSummary(this.profileState, false);
        this.vpnActionText = '连接';
        this.coreBridgeState = CoreBridgeService.getState();
        this.statusMessage = `核心未响应：${controllerReady.message}`;
        this.recordLog('warn', this.statusMessage);
        return;
      }

      const tunReady: RuntimeTunStatus = await this.waitForVpnTunReady(8, 500);
      if (!tunReady.ready) {
        TrafficPollerService.stop();
        this.stopHomeRefreshLoop();
        this.connectedAt = 0;
        this.vpnTunnelActive = false;
        this.resetHomeTrafficBaseline();
        this.clearProxyHealthState();
        this.clearControllerProxyGroups();
        this.coreBridgeState = CoreBridgeService.markControllerReady(false, '');
        await VpnService.stop();
        this.summary = CoreService.createSummary(this.profileState, false);
        this.vpnActionText = '连接';
        this.coreBridgeState = CoreBridgeService.getState();
        this.statusMessage = tunReady.message;
        this.recordLog('warn', tunReady.message);
        return;
      }

      this.coreBridgeState = CoreBridgeService.markControllerReady(true, controllerReady.version);
      this.vpnTunnelActive = true;
      await MihomoControllerService.setMode(this.normalizeProxyMode(this.proxyMode));
      this.summary = CoreService.createSummary(this.profileState, true);
      this.vpnActionText = '断开';
      this.statusMessage = `已连接 · ${controllerReady.version}`;
      this.connectedAt = Date.now();
      this.syncHomeRuntimeFields();
      this.startRuntimePolling();
      await this.refreshControllerProxies();
      await this.restoreProxySelection(restoreGroup, restoreNode);
      await this.refreshConnections();
      await this.verifySelectedProxyAfterConnection(controllerReady.version);
      this.syncHomeRuntimeFields();
      this.recordLog('info', `VPN 已连接，controller=${controllerReady.version}`);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn: connected');
    } catch (err) {
      TrafficPollerService.stop();
      this.stopHomeRefreshLoop();
      hilog.error(LOG_DOMAIN, LOG_TAG, 'toggleVpn: exception=%{public}s', JSON.stringify(err));
      this.statusMessage = '连接异常，请查看诊断页';
      this.vpnTunnelActive = false;
      this.resetHomeTrafficBaseline();
      this.clearProxyHealthState();
      this.summary = CoreService.createSummary(this.profileState, false);
      this.clearControllerProxyGroups();
      this.syncHomeRuntimeFields();
      this.recordLog('warn', this.statusMessage);
    } finally {
      this.toggling = false;
    }
  }

  private requestToggleVpn(): void {
    if (this.toggling) {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'toggleVpn skipped: already toggling');
      return;
    }
    const now: number = Date.now();
    if (now - this.lastToggleAt < 1500) {
      return;
    }
    this.lastToggleAt = now;
    this.toggleVpn();
  }

  private async prepareRuntimeForConnection(context: common.Context): Promise<RuntimeConfigResult> {
    let targetState: ProfileState = this.profileState;
    const current: ClashProfile | undefined = CoreService.getCurrentProfile(targetState);
    if (!current) {
      this.currentTab = 'profiles';
      return this.createRuntimeFailure('请先在配置页导入并启用一个配置');
    }

    if (current.type === 'remote' && current.filePath.length === 0) {
      this.statusMessage = '首次连接正在下载订阅...';
      const updateResult: SubscriptionUpdateResult = await SubscriptionService.updateProfile(context, current.uid);
      this.applyProfileState(updateResult.state);
      await this.refreshProxyNodes(updateResult.state);
      if (!updateResult.ok) {
        return this.createRuntimeFailure(updateResult.message);
      }
      targetState = updateResult.state;
    }

    let runtime: RuntimeConfigResult = await RuntimeConfigService.prepareCurrentProfile(context, targetState);
    if (!runtime.ok) {
      const latestCurrent: ClashProfile | undefined = CoreService.getCurrentProfile(targetState);
      if (latestCurrent && latestCurrent.type === 'remote') {
        this.statusMessage = '本地配置不可用，正在重新更新订阅...';
        const updateResult: SubscriptionUpdateResult = await SubscriptionService.updateProfile(context, latestCurrent.uid);
        this.applyProfileState(updateResult.state);
        await this.refreshProxyNodes(updateResult.state);
        if (!updateResult.ok) {
          return this.createRuntimeFailure(updateResult.message);
        }
        runtime = await RuntimeConfigService.prepareCurrentProfile(context, updateResult.state);
      }
    }

    return runtime;
  }

  private createRuntimeFailure(message: string): RuntimeConfigResult {
    return { ok: false, message: message, configPath: '', profileName: '', nodeCount: 0, size: '' };
  }

  private applyProfileState(state: ProfileState): void {
    const connected: boolean = this.isRuntimeConnected();
    const current: ClashProfile | undefined = CoreService.getCurrentProfile(state);
    this.profileState = state;
    const nextSummary: CoreSummary = CoreService.createSummary(state, connected);
    this.summary = connected ? {
      state: this.summary.state,
      mode: this.summary.mode,
      profileName: nextSummary.profileName,
      proxyName: this.summary.proxyName,
      uptime: this.summary.uptime,
      downloadSpeed: this.summary.downloadSpeed,
      uploadSpeed: this.summary.uploadSpeed,
      connections: this.summary.connections
    } : nextSummary;
    if (!connected) {
      this.statusMessage = current ? '配置已加载' : '请先导入或启用一个配置';
    }
    this.syncHomeRuntimeFields(state);
    this.liveProfileName = nextSummary.profileName;
    if (!connected) {
      this.liveProxyName = nextSummary.proxyName;
    }
    this.liveRefreshToken = this.liveRefreshToken + 1;
  }

  private async resumeRuntimeIfControllerAvailable(): Promise<void> {
    const status: ControllerStatus = await MihomoControllerService.checkVersion();
    if (!status.available) {
      if (this.isRuntimeConnected()) {
        this.handleRuntimeUnavailable(status.message);
      }
      return;
    }

    this.controllerStatus = status;
    this.coreBridgeState = CoreBridgeService.markControllerReady(true, status.version);
    const tunReady: RuntimeTunStatus = await this.waitForVpnTunReady(1, 0);
    if (!tunReady.ready) {
      this.vpnTunnelActive = false;
      this.connectedAt = 0;
      this.vpnActionText = '连接';
      this.summary = CoreService.createSummary(this.profileState, false);
      this.statusMessage = `controller 已连接：${status.version} · VPN 未连接`;
      await this.refreshControllerProxies();
      await this.refreshConnections();
      this.syncHomeRuntimeFields();
      return;
    }

    this.vpnTunnelActive = true;
    if (this.connectedAt <= 0) {
      this.connectedAt = Date.now();
    }
    this.vpnActionText = '断开';
    await this.refreshControllerProxies();
    this.summary = this.createLiveSummary({
      downloadSpeed: this.summary.downloadSpeed,
      uploadSpeed: this.summary.uploadSpeed,
      totalDownload: 0,
      totalUpload: 0,
      activeConnections: this.summary.connections,
      memoryUsage: '',
      uptimeSeconds: 0,
      mode: this.proxyMode,
      controllerAvailable: true,
      message: 'controller 正常'
    });
    this.statusMessage = `已连接 · ${status.version}`;
    this.startRuntimePolling();
    await this.refreshConnections();
    this.syncHomeRuntimeFields();
  }

  private async addRemoteProfile(): Promise<void> {
    const url: string = this.importUrl.trim();
    if (url.length === 0) {
      this.statusMessage = '订阅 URL 不能为空';
      return;
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      this.statusMessage = '请输入 http 或 https 开头的订阅 URL';
      return;
    }
    const name: string = this.importName.trim().length > 0 ? this.importName.trim() : this.createProfileNameFromUrl(url);
    const context = getContext(this) as common.Context;
    const profile: ClashProfile = createRemoteProfile(name, url);
    const next: ProfileState = await ProfileStore.addRemote(context, profile);
    this.importUrl = '';
    this.importName = '';
    this.showImportPanel = false;
    this.applyProfileState(next);
    this.statusMessage = `已保存订阅：${name}，正在下载...`;
    this.recordLog('info', this.statusMessage);
    // 下载刚加入的这一条，而不是 state.currentUid：当前可能是沙箱或文档里的本地配置，
    // 那样 updateProfile 只会得到「当前只支持更新远程订阅」，新订阅永远停在 0 个节点。
    const updateResult: SubscriptionUpdateResult = await SubscriptionService.updateProfile(context, profile.uid);
    if (!updateResult.ok) {
      this.applyProfileState(updateResult.state);
      await this.refreshProxyNodes(updateResult.state);
      this.statusMessage = updateResult.message;
      this.recordLog('warn', updateResult.message);
      return;
    }
    // 下载成功后才把它切成当前配置：点「保存」的意图就是要用这份订阅。
    const activeState: ProfileState = await ProfileStore.activate(context, profile.uid);
    this.applyProfileState(activeState);
    await this.refreshProxyNodes(activeState);
    const runtime: RuntimeConfigResult = await RuntimeConfigService.prepareCurrentProfile(context, activeState);
    if (runtime.ok) {
      this.runtimeConfigPath = runtime.configPath;
      this.runtimeConfigInfo = `${runtime.profileName} · ${runtime.size}`;
      this.statusMessage = `${updateResult.message}，运行配置已准备`;
    } else {
      this.statusMessage = `${updateResult.message}，${runtime.message}`;
    }
    this.syncHomeRuntimeFields();
    this.recordLog(runtime.ok ? 'info' : 'warn', this.statusMessage);
  }

  private importTabActive(key: string): boolean {
    if (key === '订阅') { return this.showImportPanel; }
    return !this.showImportPanel && this.importSegment === key;
  }

  private async handleImportEntry(key: string): Promise<void> {
    this.importSegment = key;
    if (key === '订阅') {
      this.showImportPanel = !this.showImportPanel;
      return;
    }
    this.showImportPanel = false;
    if (key === '本地文件') {
      await this.importLocalFile();
      return;
    }
    await this.importFromClipboard();
  }

  private async importFromClipboard(): Promise<void> {
    this.statusMessage = '正在读取剪贴板...';
    const context = getContext(this) as common.Context;
    const result: ClipboardImportResult = await ClipboardImportService.importProfile(context);
    this.applyProfileState(result.state);
    await this.refreshProxyNodes(result.state);
    this.statusMessage = result.message;
    this.syncHomeRuntimeFields();
    this.recordLog(result.ok ? 'info' : 'warn', result.message);
  }

  private async importLocalFile(): Promise<void> {
    this.statusMessage = '请选择本地 YAML 或订阅文本文件...';
    const context = getContext(this) as common.Context;
    const result: FileImportResult = await LocalFileImportService.pickAndImport(context);
    this.applyProfileState(result.state);
    await this.refreshProxyNodes(result.state);
    this.statusMessage = result.message;
    this.syncHomeRuntimeFields();
    this.recordLog(result.ok ? 'info' : 'warn', result.message);
  }

  private async activateProfile(uid: string): Promise<void> {
    const context = getContext(this) as common.Context;
    const next: ProfileState = await ProfileStore.activate(context, uid);
    this.applyProfileState(next);
    await this.refreshProxyNodes(next);
    this.statusMessage = '已切换当前配置';
    this.syncHomeRuntimeFields();
    this.recordLog('info', this.statusMessage);
  }

  private async removeProfile(uid: string): Promise<void> {
    const context = getContext(this) as common.Context;
    const next: ProfileState = await ProfileStore.remove(context, uid);
    this.applyProfileState(next);
    await this.refreshProxyNodes(next);
    this.statusMessage = '配置已删除';
    this.syncHomeRuntimeFields();
    this.recordLog('info', this.statusMessage);
  }

  private async updateProfile(uid: string): Promise<void> {
    this.statusMessage = '正在更新订阅...';
    const context = getContext(this) as common.Context;
    const result: SubscriptionUpdateResult = await SubscriptionService.updateProfile(context, uid);
    this.applyProfileState(result.state);
    await this.refreshProxyNodes(result.state);
    if (!result.ok || result.state.currentUid !== uid) {
      this.statusMessage = result.message;
      this.recordLog('warn', result.message);
      return;
    }
    const runtime: RuntimeConfigResult = await RuntimeConfigService.prepareCurrentProfile(context, result.state);
    if (runtime.ok) {
      this.runtimeConfigPath = runtime.configPath;
      this.runtimeConfigInfo = `${runtime.profileName} · ${runtime.size}`;
      this.statusMessage = `${result.message}，运行配置已准备`;
    } else {
      this.statusMessage = `${result.message}，${runtime.message}`;
    }
    this.syncHomeRuntimeFields();
    this.recordLog(runtime.ok ? 'info' : 'warn', this.statusMessage);
  }

  private async updateAllProfiles(): Promise<void> {
    const remoteUids: string[] = [];
    for (let index = 0; index < this.profileState.items.length; index++) {
      if (this.profileState.items[index].type === 'remote') {
        remoteUids.push(this.profileState.items[index].uid);
      }
    }
    if (remoteUids.length === 0) {
      this.statusMessage = '没有可更新的远程订阅';
      return;
    }
    this.statusMessage = `正在更新 ${remoteUids.length} 个订阅...`;
    const context = getContext(this) as common.Context;
    let okCount: number = 0;
    let latestState: ProfileState = this.profileState;
    for (let index = 0; index < remoteUids.length; index++) {
      const result: SubscriptionUpdateResult = await SubscriptionService.updateProfile(context, remoteUids[index]);
      latestState = result.state;
      if (result.ok) { okCount++; }
    }
    this.applyProfileState(latestState);
    await this.refreshProxyNodes(latestState);
    const runtime: RuntimeConfigResult = await RuntimeConfigService.prepareCurrentProfile(context, latestState);
    if (runtime.ok) {
      this.runtimeConfigPath = runtime.configPath;
      this.runtimeConfigInfo = `${runtime.profileName} · ${runtime.size}`;
    }
    this.statusMessage = `全量更新完成：${okCount}/${remoteUids.length} 个订阅成功`;
    this.syncHomeRuntimeFields();
    this.recordLog(okCount === remoteUids.length ? 'info' : 'warn', this.statusMessage);
  }

  private async refreshControllerStatus(): Promise<void> {
    const status: ControllerStatus = await MihomoControllerService.checkVersion();
    this.controllerStatus = status;
    this.coreBridgeState = CoreBridgeService.markControllerReady(status.available, status.version);
    this.statusMessage = status.available ? `controller 已连接：${status.version}` : status.message;
    this.syncHomeRuntimeFields();
    this.recordLog(status.available ? 'info' : 'warn', this.statusMessage);
    if (status.available) {
      await this.refreshControllerProxies();
      const tunReady: RuntimeTunStatus = await this.waitForVpnTunReady(1, 0);
      if (tunReady.ready) {
        this.vpnTunnelActive = true;
        this.connectedAt = Date.now();
        this.vpnActionText = '断开';
        this.startRuntimePolling();
      } else {
        this.vpnTunnelActive = false;
        this.connectedAt = 0;
        this.vpnActionText = '连接';
        this.summary = CoreService.createSummary(this.profileState, false);
        this.statusMessage = `controller 已连接：${status.version} · VPN 未连接`;
      }
      await this.refreshConnections();
      this.syncHomeRuntimeFields();
    }
  }

  /**
   * 合并全部配置：把每个已导入配置里的节点并进一份本地配置，设为当前。
   * 这样多份订阅的节点都躺在同一个配置里，由 ♻️ 自动选择 在全部节点间自动切换，
   * 不需要「某个配置全灭就手工换配置」。
   */
  private async mergeAllProfiles(): Promise<void> {
    if (this.mergingProfiles) {
      return;
    }
    const context = getContext(this) as common.Context;
    this.mergingProfiles = true;
    this.mergeStatus = '正在读取全部配置…';
    try {
      const state: ProfileState = await ProfileStore.load(context);
      const result: ProbeMergeResult = await SubscriptionProbeService.mergeProfiles(context, state);
      this.mergeStatus = result.message;
      this.recordLog(result.ok ? 'info' : 'warn', result.message);
      if (result.ok) {
        this.applyProfileState(result.state);
        this.refreshProxyNodes(result.state);
      }
    } catch (err) {
      this.mergeStatus = '合并失败：内部错误，请重试';
    } finally {
      this.mergingProfiles = false;
    }
  }

  /**
   * 订阅体检：只用当前运行内核里已经加载的叶子节点做延迟测试。
   * 全程不重载内核——重载会让内核重建 tun，把已经建立的 VPN 数据面弄断。
   * 测完用存活节点生成「<名字>-可用」并设为当前，用户点「断开」再「连接」即可生效。
   */
  private async runSubscriptionProbe(): Promise<void> {
    if (this.probeRunning) {
      return;
    }
    const context = getContext(this) as common.Context;
    this.probeRunning = true;
    this.probeProgress = '准备中…';
    this.probeStatus = '正在读取当前配置…';

    try {
      const state: ProfileState = await ProfileStore.load(context);
      let current: ClashProfile | undefined = undefined;
      for (let index = 0; index < state.items.length; index++) {
        if (state.items[index].uid === state.currentUid) {
          current = state.items[index];
          break;
        }
      }
      if (!current || current.filePath.length === 0) {
        this.probeStatus = '请先导入并启用一个配置，再体检。';
        return;
      }

      const text: string = await this.readProfileText(current.filePath);
      const entries: ProbeEntry[] = SubscriptionProbeService.splitProxyEntries(text);
      if (entries.length === 0) {
        this.probeStatus = '当前配置里没有可体检的节点（先更新订阅，或检查是不是只含 proxy-providers）';
        return;
      }

      const status: ControllerStatus = await MihomoControllerService.checkVersion();
      if (!status.available) {
        this.probeStatus = '体检需要核心在线：请先点「连接」建立 VPN，再回来体检。';
        return;
      }

      this.probeStatus = '正在读取运行中的节点…';
      const running: string[] = await SubscriptionProbeService.runningLeafNames();
      const names: string[] = SubscriptionProbeService.intersectWithRunning(entries, running);
      if (names.length === 0) {
        this.probeStatus = '当前运行的配置里没有这份订阅的节点：先点「连接」让这份配置跑起来，再回来体检。';
        return;
      }

      const limited: string[] = names.length > this.probeLimit && this.probeLimit > 0 ? names.slice(0, this.probeLimit) : names;
      this.probeStatus = `开始体检 ${limited.length} 个节点（配置内 ${entries.length} 个，内核已加载 ${running.length} 个）`;

      const options: ProbeOptions = {
        limit: this.probeLimit,
        concurrency: 48,
        timeoutMs: 5000,
        targets: this.probeStrict
          ? ['https://www.gstatic.com/generate_204', 'https://raw.githubusercontent.com/ermaozi/get_subscribe/main/subscribe/clash.yml']
          : ['https://www.gstatic.com/generate_204'],
        requireAll: this.probeStrict
      };
      const scan: ProbeScanResult = await SubscriptionProbeService.scan(limited, options, (progress) => {
        this.probeProgress = `${progress.tested}/${progress.total} · 可用 ${progress.alive}`
          + ` · 超时 ${progress.timeouts} · 失败 ${progress.errors} · ${progress.current}`;
      });
      this.probeProgress = '';
      if (scan.alive.length === 0) {
        this.probeStatus = scan.message;
        return;
      }

      const applied: ProbeApplyResult = await SubscriptionProbeService.apply(context, current.name, text, scan.alive, limited.length);
      if (!applied.ok) {
        this.probeStatus = `${scan.message}；${applied.message}`;
        return;
      }

      this.applyProfileState(applied.state);
      await this.refreshProxyNodes(applied.state);
      this.probeStatus = `${scan.message}；${applied.message}`;
      this.recordLog('info', this.probeStatus);
    } catch (err) {
      this.probeStatus = '体检失败：内部错误，请重试';
    } finally {
      this.probeRunning = false;
    }
  }

  /**
   * 一键「合并 + 体检 + 只留可用」。
   * 用户要的是「从多个订阅里筛出可用节点合并成一份、把测不通的删掉」，
   * 而这个目的靠单步操作拼不出来：内核只能测「已经加载进运行配置」的节点，
   * 所以必须先把多份订阅合成一份、重连让内核把它加载起来，才谈得上逐个体检。
   * 这里把这一串动作串成一次点击：合并 → 重连加载 → 实测全部节点 → 只写可用节点 → 再重连生效。
   */
  private async runMergeProbeApply(): Promise<void> {
    if (this.oneClickRunning || this.probeRunning || this.mergingProfiles) {
      return;
    }
    const context = getContext(this) as common.Context;
    this.oneClickRunning = true;
    this.probeProgress = '';
    try {
      // ① 合并全部配置里的节点
      this.oneClickStatus = '① 正在合并全部订阅…';
      const before: ProfileState = await ProfileStore.load(context);
      const merged: ProbeMergeResult = await SubscriptionProbeService.mergeProfiles(context, before);
      this.recordLog(merged.ok ? 'info' : 'warn', merged.message);
      if (!merged.ok) {
        this.oneClickStatus = merged.message;
        return;
      }
      this.applyProfileState(merged.state);
      await this.refreshProxyNodes(merged.state);

      // ② 重连：内核只认运行配置里的节点，不重连就测不到刚合并进来的那些
      this.oneClickStatus = `② 已合并 ${merged.nodeCount} 个节点，正在重连让内核加载…`;
      if (this.isRuntimeConnected()) {
        await this.toggleVpn();
      }
      await this.toggleVpn();
      if (!this.isRuntimeConnected()) {
        this.oneClickStatus = '重连失败：请先手动点「连接」确认能连上，再回来一键体检。';
        return;
      }

      // ③ 逐个实测
      const text: string = await this.readProfileText(merged.path);
      const entries: ProbeEntry[] = SubscriptionProbeService.splitProxyEntries(text);
      const running: string[] = await SubscriptionProbeService.runningLeafNames();
      const names: string[] = SubscriptionProbeService.intersectWithRunning(entries, running);
      if (names.length === 0) {
        this.oneClickStatus = '合并后的节点没有被内核加载：请断开再连接一次后重试。';
        return;
      }
      // 一键体检一律全量：用户要的就是"从所有订阅里筛出全部可用节点"，
      // 这里再套一个上限就等于又把后面的节点白白丢掉。
      const limited: string[] = names;
      this.oneClickStatus = `③ 正在全量实测 ${limited.length} 个节点…`;

      const options: ProbeOptions = {
        limit: 0,
        concurrency: 48,
        timeoutMs: 5000,
        targets: this.probeStrict
          ? ['https://www.gstatic.com/generate_204', 'https://raw.githubusercontent.com/ermaozi/get_subscribe/main/subscribe/clash.yml']
          : ['https://www.gstatic.com/generate_204'],
        requireAll: this.probeStrict
      };
      let lastTick: number = 0;
      const scan: ProbeScanResult = await SubscriptionProbeService.scan(limited, options, (progress) => {
        const now: number = Date.now();
        if (progress.tested < progress.total && now - lastTick < 250) {
          return;
        }
        lastTick = now;
        this.probeProgress = `${progress.tested}/${progress.total} · 可用 ${progress.alive}`
          + ` · 超时 ${progress.timeouts} · 失败 ${progress.errors}`;
      });
      this.probeProgress = '';
      if (scan.alive.length === 0) {
        this.oneClickStatus = scan.message;
        return;
      }

      // ④ 只把可用节点写成新配置（测不通的直接不写进去 = 删除）
      const applied: ProbeApplyResult = await SubscriptionProbeService.apply(
        context, '全部订阅', text, scan.alive, limited.length);
      if (!applied.ok) {
        this.oneClickStatus = `${scan.message}；${applied.message}`;
        return;
      }
      this.applyProfileState(applied.state);
      await this.refreshProxyNodes(applied.state);

      // ⑤ 再用这份「只剩可用节点」的配置重连一次，让结果立刻生效
      this.oneClickStatus = '⑤ 正在用可用节点配置重连…';
      if (this.isRuntimeConnected()) {
        await this.toggleVpn();
      }
      await this.toggleVpn();
      const finalConnected: boolean = this.isRuntimeConnected();
      this.oneClickStatus = `完成：${scan.tested} 个节点实测，留下 ${scan.alive.length} 个可用，其余已删除。` +
        (finalConnected ? '已用新配置连上。' : '新配置已保存，点「连接」即可使用。');
      this.recordLog('info', this.oneClickStatus);
    } catch (err) {
      this.oneClickStatus = '一键体检失败：内部错误，请重试。';
    } finally {
      this.oneClickRunning = false;
    }
  }

  /**
   * 把当前运行配置（proxies + 分组 + 规则 + dns 的完整 YAML）导出到用户选的目录，
   * 方便拿到别的客户端（Karing / NekoBox / ClashBox）或发给别人。
   */
  private async exportCurrentConfig(): Promise<void> {
    if (this.exporting) {
      return;
    }
    this.exporting = true;
    this.exportStatus = '正在准备导出…';
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const source: string = `${context.filesDir}/runtime/current.yaml`;
      const exists: boolean = await fileIo.access(source);
      if (!exists) {
        this.exportStatus = '还没有生成运行配置：先点「连接」跑一次，再来导出。';
        return;
      }
      const text: string = await fileIo.readText(source);
      const now: Date = new Date();
      const pad: (value: number) => string = (value: number) => value < 10 ? `0${value}` : `${value}`;
      const stamp: string = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}`;
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [`clash-harmony-${stamp}.yaml`];
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: string[] = await documentPicker.save(options);
      if (uris.length === 0) {
        this.exportStatus = '已取消导出。';
        return;
      }
      const file = fileIo.openSync(uris[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      await fileIo.write(file.fd, text);
      fileIo.closeSync(file);
      const stat = fileIo.statSync(uris[0]);
      const savedName: string = decodeURIComponent(uris[0].slice(uris[0].lastIndexOf('/') + 1));
      this.exportStatus = `已导出 ${savedName}（${Math.round(stat.size / 1024)} KB，含分组与规则），可直接导入其它客户端。`;
      this.recordLog('info', this.exportStatus);
    } catch (err) {
      this.exportStatus = `导出失败：${err instanceof Error ? err.message : '未知错误'}`;
    } finally {
      this.exporting = false;
    }
  }

  private async readProfileText(path: string): Promise<string> {
    try {
      return await fileIo.readText(path);
    } catch (err) {
      return '';
    }
  }

  private async ensureControllerReadyForProxyActions(action: string): Promise<boolean> {
    let status: ControllerStatus = await MihomoControllerService.checkVersion();
    if (status.available) {
      this.controllerStatus = status;
      this.coreBridgeState = CoreBridgeService.markControllerReady(true, status.version);
      if (!this.proxyGroupsSynced) {
        await this.refreshControllerProxies();
      }
      return true;
    }

    if (this.isRuntimeConnected()) {
      this.statusMessage = `${action}：等待 VPN 核心响应...`;
      status = await MihomoControllerService.waitForVersion(6, 500);
      this.controllerStatus = status;
      this.coreBridgeState = CoreBridgeService.markControllerReady(status.available, status.version);
      if (status.available) {
        await this.refreshControllerProxies();
        return true;
      }
      this.statusMessage = `${action}失败：${status.message}`;
      this.recordLog('warn', this.statusMessage);
      return false;
    }

    const context = getContext(this) as common.Context;
    this.statusMessage = `${action}：正在准备运行配置...`;
    const runtime: RuntimeConfigResult = await this.prepareRuntimeForConnection(context);
    if (!runtime.ok) {
      this.statusMessage = runtime.message;
      this.recordLog('warn', runtime.message);
      return false;
    }

    this.runtimeConfigPath = runtime.configPath;
    this.runtimeConfigInfo = `${runtime.profileName} · ${runtime.size}`;
    this.statusMessage = `${action}：正在启动测速核心...`;
    this.syncHomeRuntimeFields();
    this.coreBridgeState = CoreBridgeService.startCore(runtime.configPath);
    hilog.info(LOG_DOMAIN, LOG_TAG,
      'ensureControllerReady: action=%{public}s startCore running=%{public}s controllerOnly=%{public}s mode=%{public}s adapter=%{public}s kind=%{public}s supportsControllerOnly=%{public}s version=%{public}s error=%{public}s',
      action,
      this.coreBridgeState.running ? 'true' : 'false',
      this.coreBridgeState.controllerOnly ? 'true' : 'false',
      this.coreBridgeState.coreMode,
      this.coreBridgeState.adapterMode,
      this.coreBridgeState.adapterKind,
      this.coreBridgeState.supportsControllerOnly ? 'true' : 'false',
      this.coreBridgeState.adapterVersion,
      this.coreBridgeState.lastError);
    if (!this.coreBridgeState.running || !this.coreBridgeState.controllerOnly) {
      const reason: string = this.coreBridgeState.lastError.length > 0
        ? this.coreBridgeState.lastError
        : '当前 native 核心不支持 controller-only';
      this.statusMessage = `${action}失败：${reason}`;
      this.recordLog('warn', this.statusMessage);
      return false;
    }

    status = await MihomoControllerService.waitForVersion(10, 500);
    this.controllerStatus = status;
    this.coreBridgeState = CoreBridgeService.markControllerReady(status.available, status.version);
    this.syncHomeRuntimeFields();
    hilog.info(LOG_DOMAIN, LOG_TAG,
      'ensureControllerReady: action=%{public}s waitForVersion available=%{public}s version=%{public}s message=%{public}s nativeRunning=%{public}s controllerOnly=%{public}s error=%{public}s',
      action,
      status.available ? 'true' : 'false',
      status.version,
      status.message,
      this.coreBridgeState.running ? 'true' : 'false',
      this.coreBridgeState.controllerOnly ? 'true' : 'false',
      this.coreBridgeState.lastError);
    if (!status.available) {
      const nativeDetail: string = this.coreBridgeState.lastError.length > 0 ? `；native=${this.coreBridgeState.lastError}` : '';
      this.statusMessage = `${action}失败：${status.message}${nativeDetail}`;
      this.recordLog('warn', this.statusMessage);
      return false;
    }

    await MihomoControllerService.setMode(this.normalizeProxyMode(this.proxyMode));
    await this.refreshControllerProxies();
    this.statusMessage = `${action}：controller 已就绪`;
    this.recordLog('info', this.statusMessage);
    return true;
  }

  private async handleSectionAction(action: string): Promise<void> {
    if (action === '全量更新') {
      await this.updateAllProfiles();
    } else if (action === '查看') {
      this.currentTab = 'diagnostics';
    } else if (action === '关闭全部') {
      await this.closeAllControllerConnections();
    } else if (action === '导出') {
      this.statusMessage = '最近日志已在诊断页展示，文件导出将在分享能力接入后开放';
      this.recordLog('info', this.statusMessage);
    }
  }

  private async refreshProxyNodes(state?: ProfileState): Promise<void> {
    const context = getContext(this) as common.Context;
    const targetState: ProfileState = state ? state : this.profileState;
    const parsed: ParsedConfigSummary = await ClashConfigParserService.parseCurrentProfile(context, targetState);
    this.proxyStatus = parsed.message;
    const nodes: ProxyNode[] = [];
    for (let index = 0; index < parsed.nodes.length; index++) {
      nodes.push(this.mapParsedProxyNode(parsed.nodes[index], index));
    }
    this.proxyNodes = nodes;
    this.profileNodeCount = parsed.nodes.length;
    this.clearControllerProxyGroups();
  }

  private mapParsedProxyNode(node: ParsedProxyNode, index: number): ProxyNode {
    const delayState: ProxyDelayState = this.getCachedProxyDelayState(node.name);
    return {
      name: node.name,
      meta: `${node.type}${node.udp ? ' · UDP' : ''}`,
      delay: delayState.delay,
      selected: index === 0,
      status: delayState.status,
      server: node.server,
      port: node.port
    };
  }

  private async changeProxyMode(mode: 'rule' | 'global' | 'direct'): Promise<void> {
    if (this.proxyMode === mode) {
      this.statusMessage = `当前已是${this.modeLabel(mode)}模式`;
      return;
    }

    this.proxyMode = mode;
    const controllerCanApply: boolean = this.controllerStatus.available || this.coreBridgeState.controllerReady || this.proxyGroupsSynced;
    if (!controllerCanApply) {
      this.statusMessage = `已切换到${this.modeLabel(mode)}模式，连接或测速启动核心后生效`;
      this.syncHomeRuntimeFields();
      this.recordLog('info', this.statusMessage);
      return;
    }

    const ok: boolean = await MihomoControllerService.setMode(mode);
    this.statusMessage = ok ? `已切换到${this.modeLabel(mode)}模式` : '模式切换失败，controller 未响应';
    if (ok) {
      this.summary = {
        state: this.isRuntimeConnected() ? 'running' : 'stopped',
        mode: mode,
        profileName: this.currentProfileDisplayName(),
        proxyName: this.summary.proxyName,
        uptime: this.summary.uptime,
        downloadSpeed: this.summary.downloadSpeed,
        uploadSpeed: this.summary.uploadSpeed,
        connections: this.summary.connections
      };
      this.syncHomeRuntimeFields();
    }
    this.recordLog(ok ? 'info' : 'warn', this.statusMessage);
  }

  private async refreshControllerProxies(): Promise<void> {
    const previousSelectedGroup: string = this.selectedProxyGroup;
    const result: ControllerTextResult = await MihomoControllerService.getProxies();
    if (!result.ok) {
      this.proxyStatus = result.message;
      return;
    }

    const groups: ProxyGroupInfo[] = MihomoControllerService.parseProxyGroups(result.raw);
    this.proxyGroups = groups;
    if (groups.length === 0) {
      this.proxyStatus = 'controller 已连接，但未返回可选择策略组';
      return;
    }

    this.selectedProxyGroup = this.resolvePreferredProxyGroupName(groups, previousSelectedGroup);
    this.proxyGroupsSynced = true;
    this.applySelectedProxyGroup();
  }

  private clearControllerProxyGroups(): void {
    this.proxyGroups = [];
    this.proxyGroupsSynced = false;
    this.selectedProxyGroup = '';
  }

  private applySelectedProxyGroup(): void {
    const group: ProxyGroupInfo | undefined = this.findSelectedProxyGroup();
    if (!group) {
      return;
    }

    const nodes: ProxyNode[] = [];
    for (let index = 0; index < group.all.length; index++) {
      const name: string = group.all[index];
      const delayState: ProxyDelayState = this.getCachedProxyDelayState(name);
      // 合成组「全部节点（配置）」里全是真实节点，显示协议类型比重复组名有用。
      const ownType: string = group.name === ALL_NODES_GROUP ? leafTypeOf(name) : '';
      nodes.push({
        name: name,
        meta: ownType.length > 0 ? ownType : `${group.name} · ${group.type}`,
        delay: delayState.delay,
        selected: name === group.now,
        status: delayState.status
      });
    }
    this.proxyNodes = nodes;
    this.proxyStatus = `${group.name} · 当前 ${group.now.length > 0 ? group.now : '未选择'} · ${group.all.length} 个节点`;
    this.syncHomeRuntimeFields();
  }

  private findSelectedProxyGroup(): ProxyGroupInfo | undefined {
    for (let index = 0; index < this.proxyGroups.length; index++) {
      if (this.proxyGroups[index].name === this.selectedProxyGroup) {
        return this.proxyGroups[index];
      }
    }
    return this.proxyGroups.length > 0 ? this.proxyGroups[0] : undefined;
  }

  private resolvePreferredProxyGroupName(groups: ProxyGroupInfo[], previousSelectedGroup: string): string {
    if (groups.length === 0) {
      return '';
    }

    if (previousSelectedGroup.length > 0 && this.hasProxyGroup(groups, previousSelectedGroup)) {
      return previousSelectedGroup;
    }

    if (this.pendingProxyGroup.length > 0 && this.hasProxyGroup(groups, this.pendingProxyGroup)) {
      return this.pendingProxyGroup;
    }

    if (this.proxyMode === 'global' && this.hasProxyGroup(groups, 'GLOBAL')) {
      return 'GLOBAL';
    }

    // 默认落在「全部节点（配置）」：策略组常常只列子组，
    // 直接显示某一组的成员会让人误以为配置里只有几个节点。
    if (this.hasProxyGroup(groups, ALL_NODES_GROUP)) {
      return ALL_NODES_GROUP;
    }

    const trafficGroup: string = this.findRuleTrafficProxyGroupName(groups);
    if (trafficGroup.length > 0) {
      return trafficGroup;
    }

    if (previousSelectedGroup.length > 0 && this.hasProxyGroup(groups, previousSelectedGroup)) {
      return previousSelectedGroup;
    }
    return groups[0].name;
  }

  private findRuleTrafficProxyGroupName(groups: ProxyGroupInfo[]): string {
    const preferredNames: string[] = ['Proxy', 'PROXY', '🚀 节点选择', '节点选择', '自动选择', 'Auto'];
    for (let preferredIndex = 0; preferredIndex < preferredNames.length; preferredIndex++) {
      if (this.hasProxyGroup(groups, preferredNames[preferredIndex])) {
        return preferredNames[preferredIndex];
      }
    }

    for (let index = 0; index < groups.length; index++) {
      if (groups[index].name !== 'GLOBAL') {
        return groups[index].name;
      }
    }
    return '';
  }

  private hasProxyGroup(groups: ProxyGroupInfo[], groupName: string): boolean {
    for (let index = 0; index < groups.length; index++) {
      if (groups[index].name === groupName) {
        return true;
      }
    }
    return false;
  }

  private findRuntimeProxyGroup(): ProxyGroupInfo | undefined {
    if (this.proxyMode === 'global') {
      const globalGroup: ProxyGroupInfo | undefined = this.findProxyGroupByName('GLOBAL');
      if (globalGroup) {
        return globalGroup;
      }
    }

    const trafficGroupName: string = this.findRuleTrafficProxyGroupName(this.proxyGroups);
    if (trafficGroupName.length > 0) {
      const trafficGroup: ProxyGroupInfo | undefined = this.findProxyGroupByName(trafficGroupName);
      if (trafficGroup) {
        return trafficGroup;
      }
    }
    return this.findSelectedProxyGroup();
  }

  private findProxyGroupByName(groupName: string): ProxyGroupInfo | undefined {
    for (let index = 0; index < this.proxyGroups.length; index++) {
      if (this.proxyGroups[index].name === groupName) {
        return this.proxyGroups[index];
      }
    }
    return undefined;
  }

  private selectProxyGroup(groupName: string): void {
    this.selectedProxyGroup = groupName;
    this.applySelectedProxyGroup();
  }

  private async selectProxyNode(node: ProxyNode): Promise<void> {
    const previousName: string = this.getSelectedProxyNodeName();
    this.statusMessage = `正在切换节点：${node.name}`;
    let group: ProxyGroupInfo | undefined = this.findSelectedProxyGroup();
    if (group) {
      this.pendingProxyGroup = group.name;
    }
    this.pendingProxyName = node.name;
    this.markSelectedProxyNode(node.name);
    this.syncHomeRuntimeFields();
    await this.waitForUiUpdate(0);

    if (!group) {
      const ready: boolean = await this.ensureControllerReadyForProxyActions('切换节点');
      if (!ready) {
        return;
      }
      group = this.findSelectedProxyGroup();
      if (!group) {
        this.statusMessage = '当前没有可选择的策略组';
        this.recordLog('warn', this.statusMessage);
        return;
      }
    }

    const ok: boolean = await MihomoControllerService.selectProxy(group.name, node.name);
    if (!ok) {
      if (previousName.length > 0 && previousName !== node.name) {
        this.markSelectedProxyNode(previousName);
      }
      this.pendingProxyName = previousName;
      this.pendingProxyGroup = group.name;
      this.statusMessage = `切换节点失败：${group.name} -> ${node.name}`;
      this.recordLog('warn', this.statusMessage);
      return;
    }

    this.statusMessage = `已切换 ${group.name} -> ${node.name}`;
    this.pendingProxyGroup = group.name;
    this.pendingProxyName = node.name;
    this.markSelectedProxyNode(node.name);
    this.recordLog('info', this.statusMessage);
    await this.refreshControllerProxies();
    this.summary = this.createLiveSummary({
      downloadSpeed: this.summary.downloadSpeed,
      uploadSpeed: this.summary.uploadSpeed,
      totalDownload: 0,
      totalUpload: 0,
      activeConnections: this.summary.connections,
      memoryUsage: '',
      uptimeSeconds: 0,
      mode: this.proxyMode,
      controllerAvailable: this.controllerStatus.available,
      message: this.controllerStatus.message
    });
    this.syncHomeRuntimeFields();
  }

  private markSelectedProxyNode(name: string): void {
    const nodes: ProxyNode[] = [];
    for (let index = 0; index < this.proxyNodes.length; index++) {
      const node: ProxyNode = this.proxyNodes[index];
      nodes.push({
        name: node.name,
        meta: node.meta,
        delay: node.delay,
        selected: node.name === name,
        status: node.status,
        server: node.server,
        port: node.port
      });
    }
    this.proxyNodes = nodes;
  }

  private getSelectedProxyNodeName(): string {
    for (let index = 0; index < this.proxyNodes.length; index++) {
      if (this.proxyNodes[index].selected) {
        return this.proxyNodes[index].name;
      }
    }
    return '';
  }

  private async restoreProxySelection(groupName: string, proxyName: string): Promise<void> {
    if (groupName.length === 0 || proxyName.length === 0) {
      return;
    }
    const ok: boolean = await MihomoControllerService.selectProxy(groupName, proxyName);
    if (!ok) {
      this.recordLog('warn', `连接后恢复节点失败：${groupName} -> ${proxyName}`);
      return;
    }
    this.pendingProxyGroup = groupName;
    this.pendingProxyName = proxyName;
    this.selectedProxyGroup = groupName;
    this.markSelectedProxyNode(proxyName);
    await this.refreshControllerProxies();
    this.recordLog('info', `连接后已恢复节点：${groupName} -> ${proxyName}`);
  }

  private getVisibleProxyNodes(): ProxyNode[] {
    const query: string = this.proxySearchText.trim().toLowerCase();
    if (query.length === 0) {
      return this.proxyNodes;
    }

    const result: ProxyNode[] = [];
    for (let index = 0; index < this.proxyNodes.length; index++) {
      const node: ProxyNode = this.proxyNodes[index];
      const haystack: string = `${node.name} ${node.meta}`.toLowerCase();
      if (haystack.indexOf(query) >= 0) {
        result.push(node);
      }
    }
    return result;
  }

  private getVisibleProxyNodeIndexes(): number[] {
    const query: string = this.proxySearchText.trim().toLowerCase();
    const indexes: number[] = [];
    for (let index = 0; index < this.proxyNodes.length; index++) {
      if (query.length === 0) {
        indexes.push(index);
        continue;
      }
      const node: ProxyNode = this.proxyNodes[index];
      const haystack: string = `${node.name} ${node.meta}`.toLowerCase();
      if (haystack.indexOf(query) >= 0) {
        indexes.push(index);
      }
    }
    return indexes;
  }

  private getAllProxyNodeIndexes(): number[] {
    const indexes: number[] = [];
    for (let index = 0; index < this.proxyNodes.length; index++) {
      indexes.push(index);
    }
    return indexes;
  }

  private startRuntimePolling(): void {
    this.runtimePollTick = 0;
    TrafficPollerService.stop();
    this.startHomeRefreshLoop();
    this.refreshLiveRuntimeSnapshot();
  }

  private startHomeRefreshLoop(): void {
    if (this.homeRefreshIntervalId !== undefined) {
      return;
    }
    this.resetHomeTrafficBaseline();
    this.refreshLiveRuntimeSnapshot();
    this.homeRefreshIntervalId = setInterval(() => {
      this.refreshLiveRuntimeSnapshot();
    }, 1000);
  }

  private stopHomeRefreshLoop(): void {
    if (this.homeRefreshIntervalId !== undefined) {
      clearInterval(this.homeRefreshIntervalId);
      this.homeRefreshIntervalId = undefined;
    }
    this.homeRefreshInFlight = false;
  }

  private async refreshLiveRuntimeSnapshot(): Promise<void> {
    if (this.homeRefreshInFlight) {
      return;
    }
    this.homeRefreshInFlight = true;
    try {
      const connectionsResult: ControllerTextResult = await MihomoControllerService.getConnections();
      const configResult: ControllerTextResult = await MihomoControllerService.getConfig();
      if (!connectionsResult.ok || !configResult.ok) {
        this.homeRefreshFailures++;
        if (this.homeRefreshFailures >= 3 && this.isRuntimeConnected()) {
          this.handleRuntimeUnavailable(connectionsResult.ok ? configResult.message : connectionsResult.message);
        }
        return;
      }

      this.homeRefreshFailures = 0;
      this.runtimePollTick++;

      if (!this.controllerStatus.available || this.runtimePollTick % 5 === 0) {
        const status: ControllerStatus = await MihomoControllerService.checkVersion();
        if (status.available) {
          this.controllerStatus = status;
          this.coreBridgeState = CoreBridgeService.markControllerReady(true, status.version);
        }
      }

      const connections: ControllerConnectionInfo[] = MihomoControllerService.parseConnections(connectionsResult.raw);
      const totalDownload: number = this.readJsonNumber(connectionsResult.raw, 'downloadTotal');
      const totalUpload: number = this.readJsonNumber(connectionsResult.raw, 'uploadTotal');
      const activeDownloadTotal: number = this.sumConnectionDownload(connections);
      const activeUploadTotal: number = this.sumConnectionUpload(connections);
      const now: number = Date.now();
      let downloadSpeed: number = 0;
      let uploadSpeed: number = 0;
      if (this.homeTrafficBaselineReady && this.homeLastPollAt > 0 && now > this.homeLastPollAt) {
        const elapsedSeconds: number = (now - this.homeLastPollAt) / 1000;
        const totalDownloadDelta: number = Math.max(0, totalDownload - this.homeLastDownloadTotal);
        const totalUploadDelta: number = Math.max(0, totalUpload - this.homeLastUploadTotal);
        const activeDownloadDelta: number = Math.max(0, activeDownloadTotal - this.homeLastActiveDownloadTotal);
        const activeUploadDelta: number = Math.max(0, activeUploadTotal - this.homeLastActiveUploadTotal);
        downloadSpeed = Math.max(totalDownloadDelta, activeDownloadDelta) / elapsedSeconds;
        uploadSpeed = Math.max(totalUploadDelta, activeUploadDelta) / elapsedSeconds;
      }
      this.homeLastDownloadTotal = totalDownload;
      this.homeLastUploadTotal = totalUpload;
      this.homeLastActiveDownloadTotal = activeDownloadTotal;
      this.homeLastActiveUploadTotal = activeUploadTotal;
      this.homeLastPollAt = now;
      this.homeTrafficBaselineReady = true;

      const controllerMode: 'rule' | 'global' | 'direct' = this.parseControllerMode(configResult.raw);
      this.proxyMode = controllerMode;
      this.runtimeConnections = this.mapControllerConnections(connections);
      const tunReady: RuntimeTunStatus = this.parseRuntimeTunStatus(configResult.raw);
      if (!tunReady.ready) {
        this.vpnTunnelActive = false;
        this.connectedAt = 0;
        this.vpnActionText = '连接';
        this.summary = CoreService.createSummary(this.profileState, false);
        this.resetHomeTrafficBaseline();
        this.clearProxyHealthState();
        this.syncHomeRuntimeFields();
        if (!this.isSpeedTesting && !this.toggling) {
          const version: string = this.controllerStatus.version.length > 0 ? this.controllerStatus.version : 'controller';
          this.statusMessage = `controller ${version} 已就绪 · VPN 未连接`;
        }
        if (!this.isSpeedTesting && this.runtimePollTick % 3 === 0) {
          this.refreshControllerProxies();
        }
        return;
      }

      this.vpnTunnelActive = true;
      this.summary = {
        state: 'running',
        mode: controllerMode,
        profileName: this.currentProfileDisplayName(),
        proxyName: this.currentProxyLabel(),
        uptime: this.formatRuntimeUptime(),
        downloadSpeed: this.formatSpeedValue(downloadSpeed),
        uploadSpeed: this.formatSpeedValue(uploadSpeed),
        connections: connections.length
      };
      this.vpnActionText = '断开';
      if (this.connectedAt <= 0) {
        this.connectedAt = Date.now();
      }
      this.syncHomeRuntimeFields();

      if (!this.isSpeedTesting && !this.toggling) {
        const version: string = this.controllerStatus.version.length > 0 ? this.controllerStatus.version : 'controller';
        this.statusMessage = `已连接 · ${version} · ${connections.length} 连接${this.formatProxyHealthSuffix()}`;
      }
      if (!this.isSpeedTesting && this.runtimePollTick % 3 === 0) {
        this.refreshControllerProxies();
      }
    } finally {
      this.homeRefreshInFlight = false;
    }
  }

  private handleRuntimeUnavailable(message: string): void {
    TrafficPollerService.stop();
    this.stopHomeRefreshLoop();
    this.runtimePollTick = 0;
    this.connectedAt = 0;
    this.vpnTunnelActive = false;
    this.resetHomeTrafficBaseline();
    this.clearProxyHealthState();
    this.runtimeConnections = [];
    this.controllerStatus = { available: false, version: '', message: message, raw: '' };
    this.coreBridgeState = CoreBridgeService.markControllerReady(false, '');
    this.summary = CoreService.createSummary(this.profileState, false);
    this.vpnActionText = '连接';
    this.statusMessage = message.length > 0 ? message : 'controller 已断开';
    this.syncHomeRuntimeFields();
  }

  private createLiveSummary(snapshot: TrafficSnapshot): CoreSummary {
    const current: ClashProfile | undefined = CoreService.getCurrentProfile(this.profileState);
    return {
      state: 'running',
      mode: this.normalizeProxyMode(snapshot.mode),
      profileName: current ? current.name : this.currentProfileDisplayName(),
      proxyName: this.currentProxyLabel(),
      uptime: this.formatRuntimeUptime(),
      downloadSpeed: snapshot.downloadSpeed,
      uploadSpeed: snapshot.uploadSpeed,
      connections: snapshot.activeConnections
    };
  }

  private mapPollerConnections(connections: PollerConnectionInfo[]): RuntimeConnectionRow[] {
    const result: RuntimeConnectionRow[] = [];
    const limit: number = connections.length > 50 ? 50 : connections.length;
    for (let index = 0; index < limit; index++) {
      const item: PollerConnectionInfo = connections[index];
      const target: string = item.metadata.host.length > 0
        ? item.metadata.host
        : `${item.metadata.destIP}${item.metadata.type.length > 0 ? ` · ${item.metadata.type}` : ''}`;
      result.push({
        id: item.id,
        target: target.length > 0 ? target : 'unknown',
        chain: item.chains.join(' / '),
        rule: item.rule.length > 0 ? item.rule : 'MATCH',
        upload: this.formatBytes(item.upload),
        download: this.formatBytes(item.download)
      });
    }
    return result;
  }

  private mapControllerConnections(connections: ControllerConnectionInfo[]): RuntimeConnectionRow[] {
    const result: RuntimeConnectionRow[] = [];
    const limit: number = connections.length > 50 ? 50 : connections.length;
    for (let index = 0; index < limit; index++) {
      const item: ControllerConnectionInfo = connections[index];
      const target: string = item.metadata.host.length > 0
        ? item.metadata.host
        : `${item.metadata.destinationIP}:${item.metadata.destinationPort}`;
      result.push({
        id: item.id,
        target: target.length > 0 ? target : 'unknown',
        chain: item.chains.join(' / '),
        rule: item.rule.length > 0 ? item.rule : 'MATCH',
        upload: this.formatBytes(item.upload),
        download: this.formatBytes(item.download)
      });
    }
    return result;
  }

  private async refreshConnections(): Promise<void> {
    const result: ControllerTextResult = await MihomoControllerService.getConnections();
    if (!result.ok) {
      this.recordLog('warn', result.message);
      return;
    }
    const connections: ControllerConnectionInfo[] = MihomoControllerService.parseConnections(result.raw);
    this.runtimeConnections = this.mapControllerConnections(connections);
    this.summary = {
      state: this.isRuntimeConnected() ? 'running' : 'stopped',
      mode: this.summary.mode,
      profileName: this.currentProfileDisplayName(),
      proxyName: this.summary.proxyName,
      uptime: this.summary.uptime,
      downloadSpeed: this.summary.downloadSpeed,
      uploadSpeed: this.summary.uploadSpeed,
      connections: connections.length
    };
    this.syncHomeRuntimeFields();
  }

  private async closeAllControllerConnections(): Promise<void> {
    const ok: boolean = await MihomoControllerService.closeAllConnections();
    if (ok) {
      this.runtimeConnections = [];
      this.statusMessage = '已关闭全部 controller 连接';
    } else {
      this.statusMessage = '关闭连接失败，controller 未响应';
    }
    this.recordLog(ok ? 'info' : 'warn', this.statusMessage);
  }

  private async refreshRules(): Promise<void> {
    const result: ControllerTextResult = await MihomoControllerService.getRules();
    if (!result.ok) {
      this.rulesStatus = result.message;
      this.ruleLines = [];
      this.recordLog('warn', result.message);
      return;
    }
    this.ruleLines = this.pickJsonArrayPreview(result.raw, 'rules', 40);
    this.rulesStatus = `已同步 ${this.ruleLines.length} 条规则预览`;
    this.recordLog('info', this.rulesStatus);
  }

  private async refreshDnsConfig(): Promise<void> {
    const result: ControllerTextResult = await MihomoControllerService.getConfig();
    if (!result.ok) {
      this.dnsStatus = result.message;
      this.dnsLines = [];
      this.recordLog('warn', result.message);
      return;
    }
    this.dnsLines = this.pickJsonObjectPreview(result.raw, 'dns', 40);
    this.dnsStatus = this.dnsLines.length > 0 ? 'DNS 配置已同步' : '当前配置未返回 DNS 字段';
    this.recordLog('info', this.dnsStatus);
  }

  private pickJsonArrayPreview(raw: string, key: string, limit: number): string[] {
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const array = parsed[key] as Object[];
      if (!Array.isArray(array)) {
        return [];
      }
      const result: string[] = [];
      const count: number = array.length > limit ? limit : array.length;
      for (let index = 0; index < count; index++) {
        result.push(String(array[index]));
      }
      return result;
    } catch (err) {
      return raw.split('\n').slice(0, limit);
    }
  }

  private pickJsonObjectPreview(raw: string, key: string, limit: number): string[] {
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const value: Object | undefined = parsed[key];
      if (!value) {
        return [];
      }
      return JSON.stringify(value, null, 2).split('\n').slice(0, limit);
    } catch (err) {
      return raw.split('\n').slice(0, limit);
    }
  }

  private recordLog(level: string, message: string): void {
    const next: AppLogEntry[] = [{
      time: this.formatLogTime(new Date()),
      level: level,
      message: message
    }];
    for (let index = 0; index < this.appLogs.length && index < 49; index++) {
      next.push(this.appLogs[index]);
    }
    this.appLogs = next;
  }

  private formatLogTime(date: Date): string {
    const hours: string = date.getHours() < 10 ? `0${date.getHours()}` : `${date.getHours()}`;
    const minutes: string = date.getMinutes() < 10 ? `0${date.getMinutes()}` : `${date.getMinutes()}`;
    const seconds: string = date.getSeconds() < 10 ? `0${date.getSeconds()}` : `${date.getSeconds()}`;
    return `${hours}:${minutes}:${seconds}`;
  }

  private normalizeProxyMode(mode: string): 'rule' | 'global' | 'direct' {
    if (mode === 'global' || mode === 'direct') {
      return mode;
    }
    return 'rule';
  }

  private modeLabel(mode: string): string {
    if (mode === 'global') {
      return '全局';
    }
    if (mode === 'direct') {
      return '直连';
    }
    return '规则';
  }

  private formatGroupDelay(group: ProxyGroupInfo, name: string): string {
    return this.getCachedProxyDelayState(name).delay;
  }

  private currentProxyLabel(): string {
    if (!this.isRuntimeConnected()) {
      return '未连接';
    }
    const group: ProxyGroupInfo | undefined = this.findRuntimeProxyGroup();
    if (group && group.now.length > 0) {
      return `${group.name} -> ${group.now}`;
    }
    if (this.pendingProxyGroup.length > 0 && this.pendingProxyName.length > 0) {
      return `${this.pendingProxyGroup} -> ${this.pendingProxyName}`;
    }
    return this.isRuntimeConnected() ? '等待策略组同步' : '未连接';
  }

  private isRuntimeConnected(): boolean {
    return this.vpnTunnelActive;
  }

  private currentProfileDisplayName(state?: ProfileState): string {
    const targetState: ProfileState = state ? state : this.profileState;
    const current: ClashProfile | undefined = CoreService.getCurrentProfile(targetState);
    if (current) {
      return current.name;
    }
    if (this.summary.profileName.length > 0 && this.summary.profileName !== '未选择配置') {
      return this.summary.profileName;
    }
    if (this.runtimeConfigInfo.length > 0 && this.runtimeConfigInfo !== '尚未生成运行配置') {
      const separator: number = this.runtimeConfigInfo.indexOf(' · ');
      return separator > 0 ? this.runtimeConfigInfo.substring(0, separator) : this.runtimeConfigInfo;
    }
    return this.isRuntimeConnected() ? '当前运行配置' : '未选择配置';
  }

  private runtimeConfigDisplayState(): string {
    if (this.runtimeConfigInfo !== '尚未生成运行配置') {
      return '已准备';
    }
    return this.isRuntimeConnected() ? '已加载' : '未准备';
  }

  private syncHomeRuntimeFields(state?: ProfileState): void {
    const connected: boolean = this.isRuntimeConnected();
    this.liveConnected = connected;
    this.liveUptime = connected ? this.summary.uptime : '未连接';
    this.liveDownloadSpeed = connected ? this.summary.downloadSpeed : '0 KB/s';
    this.liveUploadSpeed = connected ? this.summary.uploadSpeed : '0 KB/s';
    this.liveConnections = connected ? this.summary.connections : 0;
    this.liveProfileName = this.currentProfileDisplayName(state);
    this.liveProxyName = this.currentProxyLabel();
    this.liveRuntimeConfigState = this.runtimeConfigDisplayState();
    this.liveRefreshToken = this.liveRefreshToken + 1;
  }

  private parseControllerMode(raw: string): 'rule' | 'global' | 'direct' {
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const mode = parsed['mode'];
      return typeof mode === 'string' ? this.normalizeProxyMode(mode as string) : 'rule';
    } catch (err) {
      return 'rule';
    }
  }

  private readJsonNumber(raw: string, key: string): number {
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const value = parsed[key];
      if (typeof value === 'number') {
        return value as number;
      }
      if (typeof value === 'string') {
        const parsedValue: number = Number(value as string);
        return Number.isFinite(parsedValue) ? parsedValue : 0;
      }
      return 0;
    } catch (err) {
      return 0;
    }
  }

  private resetHomeTrafficBaseline(): void {
    this.homeLastDownloadTotal = 0;
    this.homeLastUploadTotal = 0;
    this.homeLastActiveDownloadTotal = 0;
    this.homeLastActiveUploadTotal = 0;
    this.homeLastPollAt = 0;
    this.homeTrafficBaselineReady = false;
  }

  private sumConnectionDownload(connections: ControllerConnectionInfo[]): number {
    let total: number = 0;
    for (let index = 0; index < connections.length; index++) {
      total += Math.max(0, connections[index].download);
    }
    return total;
  }

  private sumConnectionUpload(connections: ControllerConnectionInfo[]): number {
    let total: number = 0;
    for (let index = 0; index < connections.length; index++) {
      total += Math.max(0, connections[index].upload);
    }
    return total;
  }

  private formatRuntimeUptime(): string {
    if (this.connectedAt <= 0) {
      return '刚刚启动';
    }
    const seconds: number = Math.floor((Date.now() - this.connectedAt) / 1000);
    return CoreService.formatUptime(seconds);
  }

  private formatBytes(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(1)} KB`;
    }
    return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  }

  private formatSpeedValue(bytesPerSecond: number): string {
    if (bytesPerSecond < 1024) {
      return `${bytesPerSecond.toFixed(1)} B/s`;
    }
    if (bytesPerSecond < 1024 * 1024) {
      return `${(bytesPerSecond / 1024).toFixed(1)} KB/s`;
    }
    return `${(bytesPerSecond / 1024 / 1024).toFixed(1)} MB/s`;
  }

  build() {
    Column() {
      this.AppBar()
      if (this.showSettings) {
        this.SettingsScreen()
      } else {
        if (this.currentTab === 'home') {
          this.HomeScreen()
        } else if (this.currentTab === 'proxies') {
          this.ProxyScreen()
        } else if (this.currentTab === 'profiles') {
          this.ProfileScreen()
        } else {
          this.DiagnosticsScreen()
        }
        this.BottomNavigation()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F8FAFC')
  }

  // ============== AppBar ==============
  @Builder
  private AppBar() {
    Row() {
      Column() {
        Text(this.showSettings ? '设置' : 'Clash Harmony')
          .fontSize(20).fontWeight(FontWeight.Bold).fontColor('#0F172A')
        Text(this.getSubtitle()).fontSize(12).fontColor('#64748B').margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)
      Button(this.showSettings ? '返回' : '设置')
        .height(34).fontSize(13).fontColor('#0F172A').backgroundColor('#EEF2F7').borderRadius(8)
        .onClick(() => { this.showSettings = !this.showSettings })
    }
    .height(56).width('100%').padding({ left: 16, right: 16 })
    .backgroundColor('#FFFFFF').border({ width: { bottom: 1 }, color: '#E2E8F0' })
  }

  // ============== BottomNav ==============
  @Builder
  private BottomNavigation() {
    Row() {
      ForEach(NAV_ITEMS, (item: NavItem) => {
        Column({ space: 2 }) {
          Text(item.shortLabel).fontSize(14).fontWeight(FontWeight.Bold)
            .fontColor(this.currentTab === item.key ? '#2563EB' : '#64748B')
          Text(item.label).fontSize(11)
            .fontColor(this.currentTab === item.key ? '#2563EB' : '#64748B')
        }
        .layoutWeight(1).justifyContent(FlexAlign.Center)
        .backgroundColor(this.currentTab === item.key ? '#EFF6FF' : '#FFFFFF')
        .onClick(() => { this.currentTab = item.key })
      }, (item: NavItem) => item.key)
    }
    .height(52).padding({ left: 10, right: 10, top: 2, bottom: 2 })
    .backgroundColor('#FFFFFF').border({ width: { top: 1 }, color: '#E2E8F0' })
  }

  // ============== Reusable Components ==============
  @Builder
  private Pill(text: string, color: string, bg: string) {
    Text(text).fontSize(12).fontWeight(FontWeight.Medium).fontColor(color)
      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
      .backgroundColor(bg).borderRadius(12)
  }

  @Builder
  private Metric(label: string, value: string) {
    Column() {
      Text(label).fontSize(12).fontColor('#64748B')
      Text(value).fontSize(16).fontWeight(FontWeight.Bold).fontColor('#0F172A').margin({ top: 4 })
    }
    .layoutWeight(1).padding(10).backgroundColor('#F8FAFC')
    .borderRadius(8).border({ width: 1, color: '#E2E8F0' })
  }

  // 状态在 @Builder 内部读取：按值传入的布尔参数不会随状态变化重绘，
  // 会出现「内容切换了但高亮没动」（诊断页分段、代理页分组都是这个坑）。
  @Builder
  private ModeButton(text: string) {
    Text(text).width('100%').height(36).textAlign(TextAlign.Center).fontSize(13)
      .fontWeight(this.diagSegment === text ? FontWeight.Bold : FontWeight.Regular)
      .fontColor(this.diagSegment === text ? '#FFFFFF' : '#475569')
      .backgroundColor(this.diagSegment === text ? '#0F766E' : '#F8FAFC').borderRadius(6)
      .border({ width: 1, color: this.diagSegment === text ? '#0F766E' : '#CBD5E1' })
  }

  @Builder
  private ProxyModeOption(text: string, mode: 'rule' | 'global' | 'direct') {
    Text(text).width('100%').height(36).textAlign(TextAlign.Center).fontSize(13)
      .fontWeight(this.proxyMode === mode ? FontWeight.Bold : FontWeight.Regular)
      .fontColor(this.proxyMode === mode ? '#FFFFFF' : '#475569')
      .backgroundColor(this.proxyMode === mode ? '#0F766E' : '#F8FAFC')
      .borderRadius(6)
      .border({ width: 1, color: this.proxyMode === mode ? '#0F766E' : '#CBD5E1' })
      .layoutWeight(1)
      .onClick(() => { this.changeProxyMode(mode) })
  }

  @Builder
  private GroupButton(text: string) {
    Text(text).fontSize(13).fontWeight(this.selectedProxyGroup === text ? FontWeight.Bold : FontWeight.Regular)
      .fontColor(this.selectedProxyGroup === text ? '#2563EB' : '#64748B')
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(this.selectedProxyGroup === text ? '#EFF6FF' : '#FFFFFF').borderRadius(8)
      .border({ width: 1, color: this.selectedProxyGroup === text ? '#BFDBFE' : '#DBE3EF' })
  }

  @Builder
  private StaticChip(text: string, active: boolean) {
    Text(text).fontSize(13).fontWeight(active ? FontWeight.Bold : FontWeight.Regular)
      .fontColor(active ? '#2563EB' : '#64748B')
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(active ? '#EFF6FF' : '#FFFFFF').borderRadius(8)
      .border({ width: 1, color: active ? '#BFDBFE' : '#DBE3EF' })
  }

  @Builder
  private ImportEntryButton(label: string, key: string) {
    Button(label).layoutWeight(1).height(38)
      .fontColor(this.importTabActive(key) ? '#FFFFFF' : '#0F172A')
      .backgroundColor(this.importTabActive(key) ? '#0F766E' : '#EEF2F7')
      .borderRadius(8)
      .onClick(() => { this.handleImportEntry(key) })
  }

  @Builder
  private SectionTitle(title: string, action: string) {
    Row() {
      Text(title).fontSize(15).fontWeight(FontWeight.Bold).fontColor('#0F172A')
      if (action.length > 0) {
        Text(action).fontSize(12).fontColor('#2563EB').onClick(() => { this.handleSectionAction(action) })
      }
    }
    .width('100%').justifyContent(FlexAlign.SpaceBetween)
  }

  @Builder
  private InfoRow(label: string, value: string) {
    Row() {
      Text(label).fontSize(13).fontColor('#64748B')
      Text(value).fontSize(14).fontWeight(FontWeight.Medium).fontColor('#0F172A')
    }
    .width('100%').justifyContent(FlexAlign.SpaceBetween)
  }

  @Builder
  private StatusLine(title: string, subtitle: string, status: string) {
    Row() {
      Column() {
        Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor('#0F172A')
        Text(subtitle).fontSize(12).fontColor('#64748B').margin({ top: 3 })
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)
      this.Pill(status, status === '正常' ? '#0F766E' : '#2563EB', status === '正常' ? '#E6FFFB' : '#EFF6FF')
    }
    .padding(10).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#E2E8F0' })
  }

  @Builder
  private ProxyNodeRow(node: ProxyNode) {
    Row() {
      Column() {
        Text(node.name).fontSize(14).fontWeight(FontWeight.Bold)
          .fontColor(node.selected ? '#064E3B' : '#0F172A')
        Text(node.meta).fontSize(12)
          .fontColor(node.selected ? '#0F766E' : '#64748B').margin({ top: 3 })
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)
      Text(node.delay).fontSize(12).fontWeight(FontWeight.Bold)
        .fontColor(node.status === 'dead' ? '#DC2626' : node.status === 'testing' ? '#2563EB' : node.status === 'slow' ? '#D97706' : node.status === 'fast' || node.status === 'normal' ? '#0F766E' : '#64748B')
    }
    .padding(10).backgroundColor(node.selected ? '#CCFBF1' : '#FFFFFF')
    .borderRadius(8).border({ width: node.selected ? 2 : 1, color: node.selected ? '#0F766E' : '#E2E8F0' })
    .onClick(() => { this.selectProxyNode(node) })
  }

  @Builder
  private ProfileRow(item: ClashProfile) {
    Row() {
      Column() {
        Text(item.name).fontSize(14).fontWeight(FontWeight.Bold).fontColor('#0F172A')
        Text(`${item.type === 'remote' ? '远程订阅' : '本地配置'} · ${formatProfileUpdatedAt(item.updatedAt)} · ${item.traffic}`)
          .fontSize(12).fontColor('#64748B').margin({ top: 3 })
        Text(`${item.nodeCount} 个节点 · ${item.filePath.length > 0 ? '已下载' : '未下载'}`)
          .fontSize(11).fontColor('#94A3B8').margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (item.uid === this.profileState.currentUid) {
        this.Pill('当前', '#0F766E', '#E6FFFB')
        Button('更新').height(30).fontSize(12).fontColor('#2563EB')
          .backgroundColor('#EFF6FF').borderRadius(8)
          .onClick(() => { this.updateProfile(item.uid) })
      } else {
        Button('启用').height(30).fontSize(12).fontColor('#2563EB')
          .backgroundColor('#EFF6FF').borderRadius(8)
          .onClick(() => { this.activateProfile(item.uid) })
      }
      Button('删').height(30).fontSize(12).fontColor('#DC2626')
        .backgroundColor('#FEF2F2').borderRadius(8)
        .onClick(() => { this.removeProfile(item.uid) })
    }
    .padding(10).backgroundColor(item.uid === this.profileState.currentUid ? '#E6FFFB' : '#FFFFFF')
    .borderRadius(8).border({ width: 1, color: item.uid === this.profileState.currentUid ? '#99F6E4' : '#E2E8F0' })
  }

  @Builder
  private SwitchRow(title: string, subtitle: string, enabled: boolean) {
    Row() {
      Column() {
        Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor('#0F172A')
        Text(subtitle).fontSize(12).fontColor('#64748B').margin({ top: 3 })
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)
      Text(enabled ? '开' : '关').fontSize(12).fontWeight(FontWeight.Bold)
        .fontColor(enabled ? '#FFFFFF' : '#64748B')
        .width(44).height(26).textAlign(TextAlign.Center)
        .backgroundColor(enabled ? '#0F766E' : '#E2E8F0').borderRadius(13)
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#E2E8F0' })
  }

  @Builder
  private LogLine(time: string, level: string, message: string) {
    Row({ space: 8 }) {
      Text(time).fontSize(11).fontColor('#64748B')
      Text(level).fontSize(11).fontColor(level === 'warn' ? '#D97706' : '#2563EB')
      Text(message).fontSize(11).fontColor('#0F172A').layoutWeight(1)
    }
    .padding({ top: 6, bottom: 6 })
  }

  @Builder
  private EmptyState(title: string, subtitle: string) {
    Column({ space: 6 }) {
      Text(title).fontSize(14).fontWeight(FontWeight.Bold).fontColor('#0F172A')
      Text(subtitle).fontSize(12).fontColor('#64748B').textAlign(TextAlign.Center)
    }
    .width('100%').padding(18).backgroundColor('#F8FAFC').borderRadius(8).border({ width: 1, color: '#E2E8F0' })
  }

  // ============== HomeScreen ==============
  @Builder
  private HomeScreen() {
    Scroll() {
      Column({ space: 12 }) {
        this.HomeStatusCard()
        this.HomeModeCard()
        this.HomeCurrentRouteCard()
        this.HomeRecentStatusCard()
      }
      .padding(16)
    }
    .layoutWeight(1)
  }

  @Builder
  private HomeStatusCard() {
    Column({ space: 14 }) {
      Row() {
        Text(`版本 ${APP_VERSION_NAME}`)
          .fontSize(13).fontWeight(FontWeight.Bold).fontColor('#334155')
        Text(`更新 ${APP_BUILD_UPDATED_AT}`)
          .fontSize(12).fontWeight(FontWeight.Medium).fontColor('#64748B')
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceBetween)
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor('#F8FAFC')
      .borderRadius(8)
      .border({ width: 1, color: '#E2E8F0' })

      Row() {
        Text(this.liveConnected ? '已连接' : '未连接')
          .fontSize(12).fontWeight(FontWeight.Bold)
          .fontColor(this.liveConnected ? '#0F766E' : '#D97706')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor(this.liveConnected ? '#E6FFFB' : '#FFF7ED')
          .borderRadius(14)
        Text(this.liveUptime)
          .fontSize(12).fontWeight(FontWeight.Bold).fontColor('#2563EB')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor('#EFF6FF').borderRadius(14)
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)

      Button() {
        Text(this.liveConnected ? '断开' : '连接')
          .fontSize(24).fontWeight(FontWeight.Bold).fontColor('#FFFFFF')
      }
        .width(124).height(124).backgroundColor('#0F766E').borderRadius(62)
        .onClick(() => { this.requestToggleVpn() })

      Row({ space: 8 }) {
        Column() {
          Text('下载').fontSize(12).fontColor('#64748B')
          Text(this.liveDownloadSpeed).fontSize(16).fontWeight(FontWeight.Bold)
            .fontColor('#0F172A').margin({ top: 4 })
        }
        .layoutWeight(1).padding(10).backgroundColor('#F8FAFC')
        .borderRadius(8).border({ width: 1, color: '#E2E8F0' })
        Column() {
          Text('上传').fontSize(12).fontColor('#64748B')
          Text(this.liveUploadSpeed).fontSize(16).fontWeight(FontWeight.Bold)
            .fontColor('#0F172A').margin({ top: 4 })
        }
        .layoutWeight(1).padding(10).backgroundColor('#F8FAFC')
        .borderRadius(8).border({ width: 1, color: '#E2E8F0' })
        Column() {
          Text('连接').fontSize(12).fontColor('#64748B')
          Text(`${this.liveConnections}`).fontSize(16).fontWeight(FontWeight.Bold)
            .fontColor('#0F172A').margin({ top: 4 })
        }
        .layoutWeight(1).padding(10).backgroundColor('#F8FAFC')
        .borderRadius(8).border({ width: 1, color: '#E2E8F0' })
      }
      .width('100%')

      Text(this.statusMessage).width('100%').fontSize(12).fontColor('#475569').textAlign(TextAlign.Center)
      Text(`${this.liveRefreshToken}`).height(1).fontSize(1).fontColor('#FFFFFF').opacity(0)
    }
    .alignItems(HorizontalAlign.Center).padding(14)
    .backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
  }

  @Builder
  private HomeModeCard() {
    Column({ space: 10 }) {
      this.SectionTitle('运行模式', '')
      Row({ space: 6 }) {
        this.ProxyModeOption('规则', 'rule')
        this.ProxyModeOption('全局', 'global')
        this.ProxyModeOption('直连', 'direct')
      }
      .width('100%').padding(4).backgroundColor('#EEF2F7').borderRadius(8)
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
  }

  @Builder
  private HomeCurrentRouteCard() {
    Column({ space: 10 }) {
      Row() {
        Text('当前链路').fontSize(15).fontWeight(FontWeight.Bold)
        Button('切换').height(30).fontSize(12).backgroundColor('#EEF2F7')
          .fontColor('#0F172A').borderRadius(8)
          .onClick(() => { this.currentTab = 'proxies' })
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)
      Row() {
        Text('配置').fontSize(13).fontColor('#64748B')
        Text(this.liveProfileName).fontSize(14).fontWeight(FontWeight.Medium).fontColor('#0F172A')
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)
      Row() {
        Text('模式').fontSize(13).fontColor('#64748B')
        Text(this.modeLabel(this.proxyMode)).fontSize(14).fontWeight(FontWeight.Medium).fontColor('#0F172A')
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)
      Row() {
        Text('策略组').fontSize(13).fontColor('#64748B')
        Text(this.liveProxyName).fontSize(14).fontWeight(FontWeight.Medium).fontColor('#0F172A')
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)
      Row() {
        Text('运行配置').fontSize(13).fontColor('#64748B')
        Text(this.liveRuntimeConfigState).fontSize(14).fontWeight(FontWeight.Medium).fontColor('#0F172A')
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
  }

  @Builder
  private HomeRecentStatusCard() {
    Column({ space: 8 }) {
      this.SectionTitle('最近状态', '查看')
      this.StatusLine('配置状态',
        this.profileState.currentUid.length > 0 ? '已选择当前配置' : '等待导入订阅',
        this.profileState.currentUid.length > 0 ? '正常' : '待处理')
      this.StatusLine('运行配置', this.runtimeConfigInfo,
        this.runtimeConfigInfo === '尚未生成运行配置' && !this.isRuntimeConnected() ? '待处理' : '正常')
      this.StatusLine('核心状态',
        this.controllerStatus.available ? `mihomo ${this.controllerStatus.version} · ${this.liveConnections} 连接` : this.controllerStatus.message,
        this.controllerStatus.available ? '正常' : '待接入')
      this.StatusLine('实时流量',
        `下行 ${this.liveDownloadSpeed} / 上行 ${this.liveUploadSpeed}`,
        this.liveConnected ? '实时' : '等待')
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
  }

  // ============== ProxyScreen ==============
  @Builder
  private ProxyScreen() {
    Scroll() {
      Column({ space: 12 }) {
        Row({ space: 6 }) {
          this.ProxyModeOption('规则', 'rule')
          this.ProxyModeOption('全局', 'global')
          this.ProxyModeOption('直连', 'direct')
        }
        .padding(4).backgroundColor('#EEF2F7').borderRadius(8)

        TextInput({ placeholder: '搜索节点、地区或提供者', text: this.proxySearchText })
          .height(40).backgroundColor('#FFFFFF').borderRadius(8)
          .onChange((value: string) => { this.proxySearchText = value })

        if (this.proxyGroups.length > 0) {
          Row({ space: 8 }) {
            ForEach(this.proxyGroups, (group: ProxyGroupInfo) => {
              Column() { this.GroupButton(group.name) }
                .onClick(() => { this.selectProxyGroup(group.name) })
            }, (group: ProxyGroupInfo) => group.name)
          }
        } else {
          Row({ space: 8 }) {
            this.StaticChip('本地预览', true)
            this.StaticChip('等待核心', false)
          }
        }

        Column({ space: 8 }) {
          Row() {
            Text(`节点列表 · ${this.getVisibleProxyNodes().length}/${this.proxyNodes.length}`).fontSize(15).fontWeight(FontWeight.Bold)
            Row({ space: 6 }) {
              Text('同步').height(30).width(58).fontSize(12).textAlign(TextAlign.Center)
                .fontColor('#2563EB').backgroundColor('#EFF6FF').borderRadius(8)
                .onClick(() => { this.refreshControllerProxies() })
              Text(this.isSpeedTesting ? '测速中' : '测速').height(30).width(72).fontSize(12).textAlign(TextAlign.Center)
                .fontColor('#FFFFFF').backgroundColor(this.isSpeedTesting ? '#64748B' : '#2563EB').borderRadius(8)
                .onClick(async () => { await this.runRealSpeedTest() })
            }
          }
          .width('100%').justifyContent(FlexAlign.SpaceBetween)
          if (this.speedTestProgress.length > 0) {
            Text(this.speedTestProgress).fontSize(12).fontColor(this.isSpeedTesting ? '#2563EB' : '#475569')
              .width('100%').padding({ top: 6, bottom: 6, left: 8, right: 8 })
              .backgroundColor(this.isSpeedTesting ? '#EFF6FF' : '#F8FAFC').borderRadius(8)
          }
          if (this.getVisibleProxyNodes().length === 0) {
            this.EmptyState('暂无节点', this.proxyStatus)
          } else {
            ForEach(this.getVisibleProxyNodes(), (node: ProxyNode) => {
              this.ProxyNodeRow(node)
            }, (node: ProxyNode) => `${node.name}-${node.delay}-${node.status ? node.status : ''}-${node.selected ? 'selected' : 'normal'}`)
          }
        }
        .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })

        this.SwitchRow('链式代理', '高级模式关闭，开启后可设置入口和出口节点', false)

        Text(this.statusMessage)
          .width('100%').fontSize(12).fontColor('#475569').textAlign(TextAlign.Center)
          .padding({ top: 4, bottom: 4 })
      }
      .padding(16)
    }
    .layoutWeight(1)
  }

  // ============== ProfileScreen ==============
  @Builder
  private ProfileScreen() {
    Scroll() {
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          this.ImportEntryButton('导入订阅', '订阅')
          this.ImportEntryButton('本地文件', '本地文件')
          this.ImportEntryButton('剪贴板', '剪贴板')
        }

        if (this.showImportPanel) { this.ImportPanel() }

        Column({ space: 8 }) {
          this.SectionTitle(`配置列表 · ${this.profileState.items.length}`, '全量更新')
          if (this.profileState.items.length === 0) {
            this.EmptyState('还没有配置', '先导入一个订阅 URL，后续会接入本地 YAML 和备份包。')
          } else {
            ForEach(this.profileState.items, (item: ClashProfile) => {
              this.ProfileRow(item)
              // key 里带上会变化的字段：ForEach 对相同 key 的条目会复用子组件、
              // 不再重新执行 @Builder，订阅下载完成后行内文字就一直是「0 个节点 · 未下载」。
            }, (item: ClashProfile) => `${item.uid}-${item.updatedAt}-${item.nodeCount}-${item.filePath.length}`)
          }
        }
        .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })

        Column({ space: 10 }) {
          this.SectionTitle('配置摘要', '')
          Row({ space: 8 }) {
            this.Metric('订阅', `${this.profileState.items.length}`)
            this.Metric('节点', `${this.profileNodeCount}`)
            this.Metric('运行配置', this.liveRuntimeConfigState)
          }
        }
        .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })

        if (this.statusMessage.length > 0) {
          Text(this.statusMessage)
            .width('100%').fontSize(12).fontColor('#475569').textAlign(TextAlign.Center)
            .padding({ top: 4, bottom: 4 })
        }
      }
      .padding(16)
    }
    .layoutWeight(1)
  }

  @Builder
  private ImportPanel() {
    Column({ space: 10 }) {
      Text('导入远程订阅').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#0F172A')
      TextInput({ placeholder: '订阅名称，可留空', text: this.importName }).height(40)
        .backgroundColor('#F8FAFC').borderRadius(8)
        .onChange((value: string) => { this.importName = value })
      TextInput({ placeholder: 'https://example.com/sub.yaml', text: this.importUrl }).height(40)
        .backgroundColor('#F8FAFC').borderRadius(8)
        .onChange((value: string) => { this.importUrl = value })
      Row({ space: 8 }) {
        Button('取消').layoutWeight(1).height(36).fontColor('#0F172A')
          .backgroundColor('#EEF2F7').borderRadius(8)
          .onClick(() => { this.showImportPanel = false })
        Button('保存').layoutWeight(1).height(36).fontColor('#FFFFFF')
          .backgroundColor('#0F766E').borderRadius(8)
          .onClick(() => { this.addRemoteProfile() })
      }
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#99F6E4' })
  }

  // ============== DiagnosticsScreen ==============
  @Builder
  private DiagnosticsScreen() {
    Scroll() {
      Column({ space: 12 }) {
        Row({ space: 6 }) {
          Column() { this.ModeButton('连接') }
            .layoutWeight(1).onClick(() => { this.diagSegment = '连接' })
          Column() { this.ModeButton('日志') }
            .layoutWeight(1).onClick(() => { this.diagSegment = '日志' })
          Column() { this.ModeButton('规则') }
            .layoutWeight(1).onClick(() => { this.diagSegment = '规则' })
          Column() { this.ModeButton('DNS') }
            .layoutWeight(1).onClick(() => { this.diagSegment = 'DNS' })
        }
        .padding(4).backgroundColor('#EEF2F7').borderRadius(8)

        if (this.diagSegment === '连接') {
          this.DiagnosticsConnectionSegment()
        } else if (this.diagSegment === '日志') {
          this.DiagnosticsLogSegment()
        } else if (this.diagSegment === '规则') {
          this.DiagnosticsRulesSegment()
        } else {
          this.DiagnosticsDnsSegment()
        }
      }
      .padding(16)
    }
    .layoutWeight(1)
  }

  @Builder
  private ProbeCard() {
    Column({ space: 8 }) {
      this.SectionTitle('订阅体检', '')
      Text('「一键体检合并」= 合并全部订阅的节点 → 自动重连让内核加载 → 全量实测每一个节点 → 只保留能用的合成一份 → 再重连生效。测不通的节点会被直接删掉。')
        .fontSize(12).fontColor('#64748B')
      Button(this.oneClickRunning ? '一键体检进行中…' : '一键体检合并（推荐）')
        .width('100%').height(38).fontSize(14).fontColor('#FFFFFF').borderRadius(8)
        .backgroundColor(this.oneClickRunning ? '#94A3B8' : '#DC2626')
        .enabled(!this.oneClickRunning)
        .onClick(() => { this.runMergeProbeApply() })
      if (this.oneClickStatus.length > 0) {
        Text(this.oneClickStatus).fontSize(12).fontColor('#B91C1C').width('100%')
      }
      Text('下面是分步操作，想自己控制节奏时用。')
        .fontSize(11).fontColor('#94A3B8')
      Row({ space: 8 }) {
        Button(this.mergingProfiles ? '合并中…' : '合并全部配置')
          .height(32).fontSize(13).fontColor('#FFFFFF').borderRadius(8)
          .backgroundColor(this.mergingProfiles ? '#94A3B8' : '#2563EB')
          .enabled(!this.mergingProfiles)
          .onClick(() => { this.mergeAllProfiles() })
        Button(this.probeRunning ? '体检中…' : '开始体检')
          .height(32).fontSize(13).fontColor('#FFFFFF').borderRadius(8)
          .backgroundColor(this.probeRunning ? '#94A3B8' : '#0F766E')
          .enabled(!this.probeRunning)
          .onClick(() => { this.runSubscriptionProbe() })
        Button(this.probeLimit === 0 ? '分步：测全部' : `分步：最多 ${this.probeLimit} 个`)
          .height(32).fontSize(12).fontColor('#0F172A').borderRadius(8).backgroundColor('#E2E8F0')
          .onClick(() => {
            this.probeLimit = this.probeLimit === 0 ? 300 : (this.probeLimit === 300 ? 800 : (this.probeLimit === 800 ? 1500 : 0));
          })
      }
      .width('100%')

      Row({ space: 10 }) {
        Text('严格：还要能连 GitHub').fontSize(12).fontColor('#475569')
        Toggle({ type: ToggleType.Switch, isOn: this.probeStrict })
          .onChange((isOn: boolean) => { this.probeStrict = isOn })
        Text(this.probeStrict ? '两个目标都通才留下' : '只要 gstatic 通就留下').fontSize(11).fontColor('#64748B')
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)

      Row({ space: 8 }) {
        Button(this.exporting ? '导出中…' : '导出当前配置')
          .height(32).fontSize(13).fontColor('#FFFFFF').borderRadius(8)
          .backgroundColor(this.exporting ? '#94A3B8' : '#7C3AED')
          .enabled(!this.exporting)
          .onClick(() => { this.exportCurrentConfig() })
        Text('含分组与规则的完整 YAML，可导入其它客户端').fontSize(11).fontColor('#64748B')
      }
      .width('100%')

      if (this.exportStatus.length > 0) {
        Text(this.exportStatus).fontSize(12).fontColor('#7C3AED').width('100%')
      }

      Text(this.mergeStatus).fontSize(12).fontColor('#475569').width('100%')

      if (this.probeProgress.length > 0) {
        Text(this.probeProgress).fontSize(12).fontColor('#0F766E').width('100%')
      }
      Text(this.probeStatus).fontSize(12).fontColor('#475569').width('100%')
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#99F6E4' })
  }

  @Builder
  private DiagnosticsConnectionSegment() {
    Column({ space: 12 }) {
      this.ProbeCard()

      Column({ space: 10 }) {
        this.SectionTitle('连接概览', '关闭全部')
        Row({ space: 8 }) {
          this.Metric('活跃', `${this.liveConnections}`)
          this.Metric('下载', this.liveDownloadSpeed)
          this.Metric('上传', this.liveUploadSpeed)
        }
      }
      .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })

      Column({ space: 8 }) {
        Row() {
          Text('核心 Controller').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#0F172A')
          Button('刷新').height(30).fontSize(12).fontColor('#FFFFFF')
            .backgroundColor('#2563EB').borderRadius(8)
            .onClick(() => { this.refreshControllerStatus() })
        }
        .width('100%').justifyContent(FlexAlign.SpaceBetween)
        this.StatusLine(
          this.controllerStatus.available ? '已连接' : '未连接',
          this.controllerStatus.available ? `mihomo ${this.controllerStatus.version}` : this.controllerStatus.message,
          this.controllerStatus.available ? '正常' : '待接入'
        )
      }
      .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })

      Column({ space: 8 }) {
        this.SectionTitle('Native Bridge', '')
        this.StatusLine('桥接状态', this.coreBridgeState.coreMode,
          this.coreBridgeState.running ? '运行' : '待接入')
        this.StatusLine('Adapter', this.coreBridgeState.adapterVersion.length > 0
          ? `${this.coreBridgeState.adapterMode} ${this.coreBridgeState.adapterVersion}`
          : this.coreBridgeState.adapterMode,
          this.coreBridgeState.adapterMode === 'real' ? '真实核心' : 'Stub')
        if (this.coreBridgeState.adapterLoadError.length > 0) {
          this.StatusLine('加载信息', this.coreBridgeState.adapterLoadError,
            this.coreBridgeState.adapterMode === 'real' ? '正常' : '待接入')
        }
        this.StatusLine('TUN FD', `system ${this.coreBridgeState.tunFd} / native ${this.coreBridgeState.nativeFd}`,
          this.coreBridgeState.nativeFd >= 0 ? '正常' : '等待')
        this.StatusLine('Controller Ready',
          this.coreBridgeState.controllerReady ? `ready ${this.coreBridgeState.controllerVersion}` : 'not ready',
          this.coreBridgeState.controllerReady ? '正常' : '等待')
        this.StatusLine('转发统计',
          `读 ${this.coreBridgeState.packetsRead} 包 (${this.coreBridgeState.bytesRead} B) / 写 ${this.coreBridgeState.packetsWritten} 包 (${this.coreBridgeState.bytesWritten} B)`,
          this.coreBridgeState.forwarderActive ? '活跃' : '停用')
        this.StatusLine('生命周期',
          `start ${this.coreBridgeState.startCount} / stop ${this.coreBridgeState.stopCount}`,
          this.coreBridgeState.lastError.length > 0 ? '异常' : '正常')
        if (this.coreBridgeState.lastError.length > 0) {
          this.StatusLine('最近错误', this.coreBridgeState.lastError, '异常')
        }
      }
      .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })

      Column({ space: 8 }) {
        this.SectionTitle('运行配置', '')
        this.StatusLine(this.runtimeConfigInfo,
          this.runtimeConfigPath.length > 0 ? this.runtimeConfigPath : '等待生成',
          this.runtimeConfigInfo === '尚未生成运行配置' ? '待处理' : '正常')
        this.StatusLine('VPN 路由', '默认路由，接管 IPv4 流量', '正常')
      }
      .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })

      Column({ space: 8 }) {
        Row() {
          Text('活跃连接').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#0F172A')
          Button('刷新').height(30).fontSize(12).fontColor('#2563EB')
            .backgroundColor('#EFF6FF').borderRadius(8)
            .onClick(() => { this.refreshConnections() })
        }
        .width('100%').justifyContent(FlexAlign.SpaceBetween)
        if (this.runtimeConnections.length === 0) {
          this.EmptyState('暂无连接数据', this.controllerStatus.available ? 'controller 已连接，等待连接产生。' : '启动 mihomo controller 后可同步活跃连接。')
        } else {
          ForEach(this.runtimeConnections, (item: RuntimeConnectionRow) => {
            this.ConnectionRow(item)
          }, (item: RuntimeConnectionRow) => item.id)
        }
      }
      .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
    }
  }

  @Builder
  private DiagnosticsLogSegment() {
    Column({ space: 8 }) {
      this.SectionTitle('最近日志', '导出')
      if (this.appLogs.length === 0) {
        this.LogLine('--:--', 'info', this.statusMessage)
        this.LogLine('--:--', 'info', this.controllerStatus.message)
      } else {
        ForEach(this.appLogs, (item: AppLogEntry) => {
          this.LogLine(item.time, item.level, item.message)
        }, (item: AppLogEntry) => `${item.time}-${item.message}`)
      }
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
  }

  @Builder
  private DiagnosticsRulesSegment() {
    Column({ space: 8 }) {
      Row() {
        Text('规则').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#0F172A')
        Button('刷新').height(30).fontSize(12).fontColor('#FFFFFF')
          .backgroundColor('#2563EB').borderRadius(8)
          .onClick(() => { this.refreshRules() })
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)
      this.StatusLine('规则同步', this.rulesStatus, this.ruleLines.length > 0 ? '正常' : '待接入')
      if (this.ruleLines.length === 0) {
        this.EmptyState('暂无规则数据', '启动 mihomo controller 后可读取 /rules。')
      } else {
        ForEach(this.ruleLines, (line: string) => {
          this.MonospaceLine(line)
        }, (line: string) => line)
      }
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
  }

  @Builder
  private DiagnosticsDnsSegment() {
    Column({ space: 8 }) {
      Row() {
        Text('DNS').fontSize(15).fontWeight(FontWeight.Bold).fontColor('#0F172A')
        Button('刷新').height(30).fontSize(12).fontColor('#FFFFFF')
          .backgroundColor('#2563EB').borderRadius(8)
          .onClick(() => { this.refreshDnsConfig() })
      }
      .width('100%').justifyContent(FlexAlign.SpaceBetween)
      this.StatusLine('DNS 配置', this.dnsStatus, this.dnsLines.length > 0 ? '正常' : '待接入')
      if (this.dnsLines.length === 0) {
        this.EmptyState('暂无 DNS 数据', '启动 mihomo controller 后可查看 DNS 配置。')
      } else {
        ForEach(this.dnsLines, (line: string) => {
          this.MonospaceLine(line)
        }, (line: string) => line)
      }
    }
    .padding(12).backgroundColor('#FFFFFF').borderRadius(8).border({ width: 1, color: '#DBE3EF' })
  }

  @Builder
  private ConnectionRow(item: RuntimeConnectionRow) {
    Column({ space: 4 }) {
      Text(item.target).fontSize(13).fontWeight(FontWeight.Bold).fontColor('#0F172A')
      Text(`${item.rule} · ${item.chain.length > 0 ? item.chain : 'DIRECT'}`)
        .fontSize(11).fontColor('#64748B')
      Text(`上行 ${item.upload} / 下行 ${item.download}`).fontSize(11).fontColor('#0F766E')
    }
    .width('100%').alignItems(HorizontalAlign.Start).padding(10)
    .backgroundColor('#F8FAFC').borderRadius(8).border({ width: 1, color: '#E2E8F0' })
  }

  @Builder
  private MonospaceLine(text: string) {
    Text(text).fontSize(11).fontColor('#334155')
      .width('100%').padding({ top: 4, bottom: 4 })
      .backgroundColor('#F8FAFC')
  }

  // ============== SettingsScreen ==============
  @Builder
  private SettingsScreen() {
    Scroll() {
      Column({ space: 12 }) {
        this.SwitchRow('后台持续运行', '连接后显示系统可见状态', true)
        this.SwitchRow('IPv6', '跟随配置，异常时提示', false)
        this.StatusLine('DNS 模式', 'fake-ip · 增强模式', '配置')
        this.StatusLine('mihomo 核心', 'Alpha 通道关闭 · 日志 info', '正常')
        this.SwitchRow('外部控制器', '仅本机访问，默认关闭局域网', false)
        this.SwitchRow('诊断包脱敏', '隐藏订阅 token、节点密码、secret', true)
        this.StatusLine('本地备份', '最近备份：今天 10:21', '导出')
      }
      .padding(16)
    }
    .layoutWeight(1)
  }

  // ============== Helpers ==============
  private async runRealSpeedTest(): Promise<void> {
    if (this.isSpeedTesting) {
      this.statusMessage = '测速正在进行，请稍候';
      return;
    }

    let targetIndexes: number[] = this.getAllProxyNodeIndexes();
    let targetNodes: ProxyNode[] = this.createProxyNodeSnapshot(targetIndexes);
    if (targetNodes.length === 0) {
      this.statusMessage = '没有节点可测';
      this.speedTestProgress = '没有节点可测';
      this.speedTestSummary = '没有节点可测';
      return;
    }

    this.isSpeedTesting = true;
    this.speedTestSummary = '';
    this.speedTestProgress = `准备测速核心 · ${targetNodes.length} 个节点`;
    this.statusMessage = `正在准备测速 ${targetNodes.length} 个节点...`;
    await this.waitForUiUpdate(80);

    let tested: number = 0;
    let reachable: number = 0;
    let timeout: number = 0;

    try {
      const ready: boolean = await this.ensureControllerReadyForProxyActions('测速');
      if (!ready) {
        this.speedTestProgress = '测速未开始：controller 未就绪';
        this.speedTestSummary = this.speedTestProgress;
        return;
      }

      targetIndexes = this.getAllProxyNodeIndexes();
      targetNodes = this.createProxyNodeSnapshot(targetIndexes);
      if (targetNodes.length === 0) {
        this.speedTestProgress = '没有节点可测';
        this.speedTestSummary = '没有节点可测';
        this.statusMessage = '没有节点可测';
        return;
      }

      const blocked: SpeedTestBlockedState | undefined = this.getSpeedTestBlockedState(targetNodes.length);
      if (blocked) {
        this.updateProxyNodeDelayBatch(this.createDelayUpdates(targetNodes, blocked.nodeDelay, blocked.nodeStatus));
        this.statusMessage = blocked.statusMessage;
        this.speedTestProgress = blocked.progress;
        this.speedTestSummary = blocked.summary;
        this.recordLog('warn', blocked.statusMessage);
        return;
      }

      this.speedTestProgress = `测速中 0/${targetNodes.length} · 0 可达`;
      this.statusMessage = `正在测速 0/${targetNodes.length}...`;
      this.updateProxyNodeDelayBatch(this.createDelayUpdates(targetNodes, '测试中...', 'testing'));

      await this.waitForUiUpdate(80);

      const batchSize: number = 12;
      for (let offset = 0; offset < targetNodes.length; offset += batchSize) {
        const batchNodes: ProxyNode[] = [];
        const tasks: Promise<number>[] = [];
        const end: number = offset + batchSize > targetNodes.length ? targetNodes.length : offset + batchSize;
        for (let cursor = offset; cursor < end; cursor++) {
          const node: ProxyNode = targetNodes[cursor];
          batchNodes.push(node);
          tasks.push(this.measureProxyNodeDelay(node));
        }

        const delays: number[] = await Promise.all(tasks);
        const updates: ProxyDelayUpdate[] = [];
        for (let index = 0; index < delays.length; index++) {
          const node: ProxyNode = batchNodes[index];
          const result = TcpDelayTestService.formatDelay(delays[index]);
          updates.push({ name: node.name, delay: result.delay, status: result.status });
          tested = tested + 1;
          if (delays[index] > 0) {
            reachable = reachable + 1;
          } else {
            timeout = timeout + 1;
          }
        }
        this.updateProxyNodeDelayBatch(updates);
        this.speedTestProgress = '测速中 ' + tested + '/' + targetNodes.length + ' · ' + reachable + ' 可达 · ' + timeout + ' timeout';
        this.statusMessage = '测速: ' + tested + '/' + targetNodes.length + ' (' + reachable + ' 可达)';
        await this.waitForUiUpdate(0);
      }
      this.speedTestSummary = '测速完成 ' + tested + '/' + targetNodes.length + ' · ' + reachable + ' 可达 · ' + timeout + ' timeout';
      this.speedTestProgress = this.speedTestSummary;
      this.statusMessage = '测速完成: ' + tested + ' 个节点, ' + reachable + ' 可达';
      await this.autoSelectReachableProxyAfterSpeedTest();
    } finally {
      this.isSpeedTesting = false;
    }
  }

  private waitForUiUpdate(durationMs: number): Promise<void> {
    return new Promise((resolve: () => void) => {
      setTimeout(resolve, durationMs);
    });
  }

  private async measureProxyNodeDelay(node: ProxyNode): Promise<number> {
    if (!this.controllerStatus.available && !this.coreBridgeState.controllerReady) {
      return -1;
    }

    for (let urlIndex = 0; urlIndex < DELAY_TEST_URLS.length; urlIndex++) {
      const result: ControllerTextResult = await MihomoControllerService.testDelay(
        node.name,
        DELAY_TEST_TIMEOUT_MS,
        DELAY_TEST_URLS[urlIndex]
      );
      const delay: number = this.parseControllerDelay(result);
      if (delay > 0) {
        return delay;
      }
    }
    return -1;
  }

  private async measureProxyNodeDelayWithRetry(name: string, attempts: number): Promise<number> {
    // 刚连上时核心还没跑完 url-test，第一次测经常直接失败，重试两次再下结论
    for (let attempt = 0; attempt < attempts; attempt++) {
      const delay: number = await this.measureProxyNodeDelay({
        name: name,
        meta: '',
        delay: '待测',
        selected: true
      });
      if (delay > 0) {
        return delay;
      }
      if (attempt + 1 < attempts) {
        await this.waitForUiUpdate(1500);
      }
    }
    return -1;
  }

  private resolveEffectiveNodeName(start: string): string {
    let name: string = start;
    for (let depth = 0; depth < 8; depth++) {
      let next: string = '';
      for (let index = 0; index < this.proxyGroups.length; index++) {
        if (this.proxyGroups[index].name === name) {
          next = this.proxyGroups[index].now;
          break;
        }
      }
      if (next.length === 0 || next === name) {
        return name;
      }
      name = next;
    }
    return name;
  }

  private async pickReachableNodeInGroup(groupName: string): Promise<ReachableNode | undefined> {
    for (let urlIndex = 0; urlIndex < DELAY_TEST_URLS.length; urlIndex++) {
      const result: ControllerTextResult =
        await MihomoControllerService.testGroupDelay(groupName, DELAY_TEST_TIMEOUT_MS, DELAY_TEST_URLS[urlIndex]);
      if (!result.ok) {
        continue;
      }
      try {
        const parsed = JSON.parse(result.raw) as Record<string, number>;
        const names: string[] = Object.keys(parsed);
        let bestName: string = '';
        let bestDelay: number = 0;
        for (let index = 0; index < names.length; index++) {
          const value: number = parsed[names[index]];
          if (value > 0 && (bestDelay === 0 || value < bestDelay)) {
            bestName = names[index];
            bestDelay = value;
          }
        }
        if (bestName.length > 0) {
          return { name: bestName, delay: bestDelay };
        }
      } catch (err) {
      }
    }
    return undefined;
  }

  private async verifySelectedProxyAfterConnection(controllerVersion: string): Promise<void> {
    const group: ProxyGroupInfo | undefined = this.findRuntimeProxyGroup();
    const selection: string = group && group.now.length > 0 ? group.now : this.getSelectedProxyNodeName();
    if (selection.length === 0) {
      this.clearProxyHealthState();
      this.statusMessage = `已连接 · ${controllerVersion} · 未找到当前节点`;
      this.recordLog('warn', this.statusMessage);
      return;
    }

    // 组现在指向的常常是另一个组（🌐 Default → ♻️ 自动选择 → 某个节点），
    // 测「组」本身在 url-test 还没跑完时必然失败，所以先解析到真正的节点再测。
    const effective: string = this.resolveEffectiveNodeName(selection);
    const label: string = effective === selection ? effective : `${selection} → ${effective}`;
    this.statusMessage = `VPN 隧道已建立，正在检测当前节点：${label}`;
    this.syncHomeRuntimeFields();

    let delay: number = await this.measureProxyNodeDelayWithRetry(effective, 3);
    let reportedName: string = effective;
    let reachableInGroup: boolean = false;

    if (delay <= 0 && group) {
      // 兜底：让内核把组内节点全测一遍，挑一个真正可达的报出来
      const best: ReachableNode | undefined = await this.pickReachableNodeInGroup(group.name);
      if (best !== undefined) {
        // 组内条目本身也可能是组，再往下一层取到真正的节点，界面才不会显示一个组名
        reportedName = this.resolveEffectiveNodeName(best.name);
        if (reportedName !== best.name) {
          const leafDelay: number = await this.measureProxyNodeDelayWithRetry(reportedName, 1);
          delay = leafDelay > 0 ? leafDelay : best.delay;
        } else {
          delay = best.delay;
        }
        reachableInGroup = true;
      }
    }

    this.proxyHealthCheckedAt = Date.now();
    this.proxyHealthNode = reportedName;
    this.proxyHealthOk = delay > 0;
    this.proxyHealthDelay = delay > 0 ? delay : 0;

    if (delay > 0) {
      this.statusMessage = `已连接 · ${controllerVersion} · 当前节点可达 ${delay} ms（${reportedName}）`;
      this.recordLog('info', this.statusMessage);
      return;
    }

    this.statusMessage = `VPN 隧道已建立，但当前节点不可达：${label} · 请在代理页重新测速并切换节点`;
    this.recordLog('warn', this.statusMessage);
  }

  private clearProxyHealthState(): void {
    this.proxyHealthCheckedAt = 0;
    this.proxyHealthOk = false;
    this.proxyHealthDelay = 0;
    this.proxyHealthNode = '';
  }

  private formatProxyHealthSuffix(): string {
    if (this.proxyHealthCheckedAt <= 0 || this.proxyHealthNode.length === 0) {
      return '';
    }
    if (Date.now() - this.proxyHealthCheckedAt > 120000) {
      return '';
    }
    if (this.proxyHealthOk) {
      return ` · ${this.proxyHealthNode} ${this.proxyHealthDelay} ms`;
    }
    return ` · ${this.proxyHealthNode} 不可达`;
  }

  private async autoSelectReachableProxyAfterSpeedTest(): Promise<void> {
    const selectedName: string = this.getSelectedProxyNodeName();
    let selectedReachable: boolean = false;
    let bestNode: ProxyNode | undefined = undefined;
    let bestDelay: number = 0;

    for (let index = 0; index < this.proxyNodes.length; index++) {
      const node: ProxyNode = this.proxyNodes[index];
      const delay: number = this.parseDelayText(node.delay);
      if (delay <= 0) {
        continue;
      }
      if (node.name === selectedName) {
        selectedReachable = true;
      }
      if (!bestNode || delay < bestDelay) {
        bestNode = node;
        bestDelay = delay;
      }
    }

    if (!bestNode) {
      return;
    }
    if (selectedReachable && selectedName.length > 0) {
      return;
    }

    const group: ProxyGroupInfo | undefined = this.findSelectedProxyGroup();
    if (!group) {
      this.markSelectedProxyNode(bestNode.name);
      this.pendingProxyName = bestNode.name;
      this.statusMessage = `当前节点不可达，已预选最快可达节点：${bestNode.name} · ${bestNode.delay}`;
      this.recordLog('info', this.statusMessage);
      this.syncHomeRuntimeFields();
      return;
    }

    const ok: boolean = await MihomoControllerService.selectProxy(group.name, bestNode.name);
    if (!ok) {
      this.statusMessage = `最快可达节点选择失败：${group.name} -> ${bestNode.name}`;
      this.recordLog('warn', this.statusMessage);
      return;
    }

    this.pendingProxyGroup = group.name;
    this.pendingProxyName = bestNode.name;
    this.markSelectedProxyNode(bestNode.name);
    await this.refreshControllerProxies();
    this.statusMessage = `当前节点不可达，已切换最快可达节点：${bestNode.name} · ${bestNode.delay}`;
    this.speedTestProgress = `${this.speedTestSummary} · 已切换 ${bestNode.delay}`;
    this.recordLog('info', this.statusMessage);
    this.syncHomeRuntimeFields();
  }

  private parseDelayText(delay: string): number {
    if (delay.endsWith(' ms')) {
      return parseInt(delay.substring(0, delay.length - 3));
    }
    return 0;
  }

  private getSpeedTestBlockedState(targetCount: number): SpeedTestBlockedState | undefined {
    if (!this.controllerStatus.available && !this.coreBridgeState.controllerReady) {
      return {
        nodeDelay: '核心未就绪',
        nodeStatus: 'pending',
        statusMessage: `controller 未就绪，未对 ${targetCount} 个节点发起测速`,
        progress: `未开始：controller 未就绪，未对 ${targetCount} 个节点发起测速`,
        summary: '测速未开始：controller 未就绪；节点未标记 timeout'
      };
    }

    return undefined;
  }

  private parseControllerDelay(result: ControllerTextResult): number {
    if (!result.ok) {
      return -1;
    }
    try {
      const parsed = JSON.parse(result.raw) as Record<string, number>;
      const delay: number = parsed['delay'];
      return delay > 0 ? delay : -1;
    } catch (err) {
      return -1;
    }
  }

  private async waitForVpnTunReady(maxAttempts: number, intervalMs: number): Promise<RuntimeTunStatus> {
    let latest: RuntimeTunStatus = {
      ready: false,
      message: 'VPN TUN 尚未就绪',
      raw: '',
      enabled: false,
      fileDescriptor: 0,
      stack: ''
    };

    for (let index = 0; index < maxAttempts; index++) {
      const result: ControllerTextResult = await MihomoControllerService.getConfig();
      if (result.ok) {
        latest = this.parseRuntimeTunStatus(result.raw);
      } else {
        latest = {
          ready: false,
          message: `读取 TUN 状态失败：${result.message}`,
          raw: result.raw,
          enabled: false,
          fileDescriptor: 0,
          stack: ''
        };
      }

      if (latest.ready) {
        return latest;
      }
      if (index < maxAttempts - 1) {
        await this.waitForUiUpdate(intervalMs);
      }
    }
    return latest;
  }

  private parseRuntimeTunStatus(raw: string): RuntimeTunStatus {
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const tun = parsed['tun'] as Record<string, Object>;
      if (!tun) {
        return {
          ready: false,
          message: 'VPN TUN 未启用：controller 未返回 tun 配置',
          raw: raw,
          enabled: false,
          fileDescriptor: 0,
          stack: ''
        };
      }

      const enabled: boolean = tun['enable'] === true;
      const fdValue: Object = tun['file-descriptor'];
      const fileDescriptor: number = typeof fdValue === 'number' ? fdValue as number : 0;
      const stackValue: Object = tun['stack'];
      const stack: string = typeof stackValue === 'string' ? stackValue as string : '';
      const ready: boolean = enabled && fileDescriptor > 0;
      return {
        ready: ready,
        message: ready ? `VPN TUN 已启用：fd=${fileDescriptor} stack=${stack}` :
          `VPN TUN 未启用：enable=${enabled ? 'true' : 'false'} fd=${fileDescriptor} stack=${stack}`,
        raw: raw,
        enabled: enabled,
        fileDescriptor: fileDescriptor,
        stack: stack
      };
    } catch (err) {
      return {
        ready: false,
        message: 'VPN TUN 状态解析失败',
        raw: raw,
        enabled: false,
        fileDescriptor: 0,
        stack: ''
      };
    }
  }

  private updateProxyNodeDelay(targetIndex: number, targetName: string, delay: string, status: string): void {
    this.updateProxyNodeDelayBatch([{ name: targetName, delay: delay, status: status }]);
  }

  private updateVisibleProxyNodeDelay(targetIndexes: number[], delay: string, status: string): void {
    const updates: ProxyDelayUpdate[] = [];
    for (let index = 0; index < targetIndexes.length; index++) {
      const nodeIndex: number = targetIndexes[index];
      if (nodeIndex >= 0 && nodeIndex < this.proxyNodes.length) {
        updates.push({ name: this.proxyNodes[nodeIndex].name, delay: delay, status: status });
      }
    }
    this.updateProxyNodeDelayBatch(updates);
  }

  private updateProxyNodeDelayBatch(updates: ProxyDelayUpdate[]): void {
    if (updates.length === 0) {
      return;
    }

    const updateMap: Record<string, ProxyDelayState> = {};
    for (let index = 0; index < updates.length; index++) {
      const update: ProxyDelayUpdate = updates[index];
      if (update.name.length === 0) {
        continue;
      }
      updateMap[update.name] = {
        delay: update.delay,
        status: update.status
      };
      this.proxyDelayCache[update.name] = {
        delay: update.delay,
        status: update.status
      };
    }

    const nodes: ProxyNode[] = [];
    for (let index = 0; index < this.proxyNodes.length; index++) {
      const node: ProxyNode = this.proxyNodes[index];
      const updated: ProxyDelayState | undefined = updateMap[node.name];
      if (updated) {
        nodes.push(this.copyProxyNodeWithDelay(node, updated.delay, updated.status));
      } else {
        const cached: ProxyDelayState = this.getCachedProxyDelayState(node.name);
        nodes.push(this.copyProxyNodeWithDelay(node, cached.delay, cached.status));
      }
    }
    this.proxyNodes = nodes;
  }

  private createProxyNodeSnapshot(indexes: number[]): ProxyNode[] {
    const nodes: ProxyNode[] = [];
    for (let index = 0; index < indexes.length; index++) {
      const nodeIndex: number = indexes[index];
      if (nodeIndex < 0 || nodeIndex >= this.proxyNodes.length) {
        continue;
      }
      const node: ProxyNode = this.proxyNodes[nodeIndex];
      nodes.push({
        name: node.name,
        meta: node.meta,
        delay: node.delay,
        selected: node.selected,
        status: node.status,
        server: node.server,
        port: node.port
      });
    }
    return nodes;
  }

  private createDelayUpdates(nodes: ProxyNode[], delay: string, status: string): ProxyDelayUpdate[] {
    const updates: ProxyDelayUpdate[] = [];
    for (let index = 0; index < nodes.length; index++) {
      updates.push({ name: nodes[index].name, delay: delay, status: status });
    }
    return updates;
  }

  private getCachedProxyDelayState(name: string): ProxyDelayState {
    const cached: ProxyDelayState | undefined = this.proxyDelayCache[name];
    if (cached && cached.delay.length > 0) {
      return {
        delay: cached.delay,
        status: cached.status
      };
    }
    return {
      delay: '待测',
      status: 'pending'
    };
  }

  private copyProxyNodeWithDelay(node: ProxyNode, delay: string, status: string): ProxyNode {
    return {
      name: node.name,
      meta: node.meta,
      delay: delay,
      selected: node.selected,
      status: status,
      server: node.server ? node.server : '',
      port: node.port ? node.port : 0
    };
  }

  private getSubtitle(): string {
    if (this.showSettings) { return 'VPN · DNS · 核心' }
    if (this.currentTab === 'proxies') {
      if (this.profileState.currentUid.length === 0) { return '请先导入配置' }
      if (this.proxyGroups.length > 0) {
        return `节点 ${this.profileNodeCount} 个 · 分组 ${this.proxyGroups.length} 个 · 当前组 ${this.selectedProxyGroup.length > 0 ? this.selectedProxyGroup : '未选择'}`
      }
      return '节点列表 · 等待核心同步'
    }
    if (this.currentTab === 'profiles') { return `${this.profileState.items.length} 个配置` }
    if (this.currentTab === 'diagnostics') {
      return this.controllerStatus.available ? `controller ${this.controllerStatus.version}` : '诊断与运行配置'
    }
    return this.liveConnected ? `已连接 · ${this.modeLabel(this.proxyMode)}模式` : '未连接'
  }

  private createProfileNameFromUrl(url: string): string {
    let value: string = url;
    value = value.replace('https://', '').replace('http://', '');
    const slashIndex: number = value.indexOf('/');
    if (slashIndex > 0) { value = value.substring(0, slashIndex) }
    return value.length > 0 ? value : '远程订阅';
  }
}
