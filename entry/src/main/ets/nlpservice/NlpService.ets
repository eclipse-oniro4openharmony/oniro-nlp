/*
 * Copyright (c) 2026 Eclipse Oniro for OpenHarmony contributors.
 * SPDX-License-Identifier: Apache-2.0
 *
 * Network location provider (NLP) for OpenHarmony.
 *
 * The location service (lbsservice_network, NetworkAbility) connects to the
 * bundle and ability named by const.location.nlp_service_name and
 * const.location.nlp_ability_name, and speaks a small binder protocol to the
 * remote object returned by onConnect:
 *
 *   code 1 REQUEST_NETWORK_LOCATION: string16 uuid, int64 interval (ms),
 *          int32 nlp request type, remote callback, string16 bundle or uid
 *   code 2 REMOVE_NETWORK_LOCATION:  string16 uuid, string16 bundle
 *
 * Reports go to the callback (location.ILocatorCallback, NetworkCallbackHost):
 *   code 1 RECEIVE_LOCATION_INFO_EVENT_V9: Location::Marshalling, then the
 *          two string16 "NLP status" fields (cellId, locateType)
 *   code 3 RECEIVE_ERROR_INFO_EVENT: int32 error, string16 message, string16 uuid
 *
 * The position comes from BeaconDB (https://beacondb.net), an MLS-compatible
 * geolocation service with open data: the nearby WiFi access points are
 * sent, and with considerIp the service falls back to the public IP address
 * when none of them is known. The location service only asks while the
 * location switch is on.
 */
import { ServiceExtensionAbility, Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { systemDateTime } from '@kit.BasicServicesKit';

const DOMAIN = 0x2564; // app domains are 16-bit
const TAG = 'OniroNlp';

const NLP_DESCRIPTOR = 'location.INetworkProvider';
const CALLBACK_DESCRIPTOR = 'location.ILocatorCallback';
const REQUEST_NETWORK_LOCATION = 1;
const REMOVE_NETWORK_LOCATION = 2;
const RECEIVE_LOCATION_INFO_EVENT_V9 = 1;
const RECEIVE_ERROR_INFO_EVENT = 3;
const LOCATING_FAILED_INTERNET_ACCESS_FAILURE = -5;
const NETWORK_TYPE = 2;

/* The location service runs as the "gps" user (locationhub). */
const LOCATION_SERVICE_UID = 1021;

const GEOLOCATE_URL = 'https://api.beacondb.net/v1/geolocate';
/* BeaconDB asks clients for a User-Agent that names the software. */
const USER_AGENT = 'OniroNLP/1.0 (OpenHarmony; +https://github.com/eclipse-oniro4openharmony)';
const HTTP_TIMEOUT_MS = 10000;
/* Reuse a position this long while the WiFi set is unchanged... */
const CACHE_SAME_APS_MS = 5 * 60 * 1000;
/* ...and at most this often when it has changed. */
const MIN_QUERY_GAP_MS = 30 * 1000;
const MIN_REPORT_INTERVAL_MS = 1000;
const MAX_APS = 20;
/* Scan results older than this are not sent. */
const MAX_AP_AGE_MS = 2 * 60 * 1000;
/* How long to wait for a scan we asked for. */
const SCAN_WAIT_MS = 4000;

class AccessPoint {
  macAddress: string = '';
  signalStrength: number = 0;
  frequency: number = 0;
  age: number = 0;
}

class GeolocateBody {
  considerIp: boolean = true;
  wifiAccessPoints: AccessPoint[] = [];
}

class LatLng {
  lat: number = 0;
  lng: number = 0;
}

class GeolocateReply {
  location?: LatLng;
  accuracy?: number;
}

class Fix {
  latitude: number = 0;
  longitude: number = 0;
  accuracy: number = 0;
  wallMs: number = 0;
  source: string = '';
}

class Request {
  uuid: string = '';
  intervalMs: number = 0;
  callback: rpc.IRemoteObject | null = null;
  timer: number = -1;
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, ms));
}

function nowMs(): number {
  return Date.now();
}

function bootNs(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP, true);
}

/* "_nomap" marks a network whose owner opted out of location databases.
 * Locally administered BSSIDs are kept: ISP boxes and mesh systems use them
 * for their extra radios, and with GET_WIFI_PEERS_MAC the framework reports
 * the real ones, not randomized ones. */
function usable(ap: wifiManager.WifiScanInfo): boolean {
  if (ap.bssid === undefined || ap.bssid.length !== 17) {
    return false;
  }
  return ap.ssid === undefined || !ap.ssid.endsWith('_nomap');
}

class Engine {
  private requests: Map<string, Request> = new Map<string, Request>();
  private last: Fix | null = null;
  private lastKey: string = '';
  private lastQueryMs: number = 0;
  private inFlight: Promise<Fix | null> | null = null;

  add(req: Request): void {
    this.remove(req.uuid);
    this.requests.set(req.uuid, req);
    hilog.info(DOMAIN, TAG, 'request %{public}s, interval %{public}d ms', req.uuid, req.intervalMs);
    this.tick(req.uuid);
    const period = Math.max(req.intervalMs, MIN_REPORT_INTERVAL_MS);
    req.timer = setInterval(() => this.tick(req.uuid), period);
  }

  remove(uuid: string): void {
    const req = this.requests.get(uuid);
    if (req === undefined) {
      return;
    }
    clearInterval(req.timer);
    this.requests.delete(uuid);
    hilog.info(DOMAIN, TAG, 'removed %{public}s', uuid);
  }

  clear(): void {
    this.requests.forEach((req: Request) => clearInterval(req.timer));
    this.requests.clear();
  }

  private async tick(uuid: string): Promise<void> {
    const fix = await this.locate();
    const req = this.requests.get(uuid);
    if (req === undefined || req.callback === null) {
      return;
    }
    if (fix === null) {
      this.sendError(req, LOCATING_FAILED_INTERNET_ACCESS_FAILURE, 'no network position');
      return;
    }
    this.sendLocation(req, fix);
  }

  private scan(): AccessPoint[] {
    const aps: AccessPoint[] = [];
    try {
      if (!wifiManager.isWifiActive()) {
        return aps;
      }
      const all = wifiManager.getScanInfoList();
      const list = all.filter((ap: wifiManager.WifiScanInfo) => usable(ap))
        .sort((a: wifiManager.WifiScanInfo, b: wifiManager.WifiScanInfo) => b.rssi - a.rssi);
      for (const ap of list) {
        /* timestamp is the scan time in microseconds since boot; a value
         * that does not fit that reading is taken as "age unknown". */
        let ageMs = Math.round((bootNs() / 1000 - ap.timestamp) / 1000);
        if (ageMs < 0 || ageMs > 60 * 60 * 1000) {
          ageMs = 0;
        } else if (ageMs > MAX_AP_AGE_MS) {
          continue;
        }
        const out = new AccessPoint();
        out.macAddress = ap.bssid.toLowerCase();
        out.signalStrength = ap.rssi;
        out.frequency = ap.frequency;
        out.age = ageMs;
        aps.push(out);
        if (aps.length >= MAX_APS) {
          break;
        }
      }
      hilog.debug(DOMAIN, TAG, 'scan: %{public}d results, %{public}d usable, %{public}d recent',
        all.length, list.length, aps.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'wifi scan: %{public}s', JSON.stringify(e));
    }
    return aps;
  }

  /* One query at a time; every pending request shares its result. */
  private locate(): Promise<Fix | null> {
    if (this.inFlight === null) {
      this.inFlight = this.refresh().finally(() => {
        this.inFlight = null;
      });
    }
    return this.inFlight;
  }

  private async refresh(): Promise<Fix | null> {
    let aps = this.scan();
    const now = nowMs();
    if (this.last !== null) {
      const age = now - this.last.wallMs;
      if ((this.keyOf(aps) === this.lastKey && age < CACHE_SAME_APS_MS) ||
        now - this.lastQueryMs < MIN_QUERY_GAP_MS) {
        return this.last;
      }
    }
    /* A query is due. With no recent scan results, ask for a scan and give
     * it a moment, or the query goes out on the IP address alone. */
    if (aps.length === 0 && this.wifiActive()) {
      try {
        wifiManager.startScan();
        await sleep(SCAN_WAIT_MS);
        aps = this.scan();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'startScan: %{public}s', JSON.stringify(e));
      }
    }
    this.lastQueryMs = nowMs();
    const fix = await this.query(aps);
    if (fix === null) {
      return this.last;
    }
    this.last = fix;
    this.lastKey = this.keyOf(aps);
    return fix;
  }

  private keyOf(aps: AccessPoint[]): string {
    return aps.map((ap: AccessPoint) => ap.macAddress).sort().join(',');
  }

  private wifiActive(): boolean {
    try {
      return wifiManager.isWifiActive();
    } catch (e) {
      return false;
    }
  }

  private async query(aps: AccessPoint[]): Promise<Fix | null> {
    const body = new GeolocateBody();
    body.wifiAccessPoints = aps;
    const client = http.createHttp();
    try {
      const resp = await client.request(GEOLOCATE_URL, {
        method: http.RequestMethod.POST,
        header: { 'Content-Type': 'application/json', 'User-Agent': USER_AGENT },
        extraData: JSON.stringify(body),
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: HTTP_TIMEOUT_MS,
        readTimeout: HTTP_TIMEOUT_MS,
      });
      if (resp.responseCode !== 200) {
        hilog.warn(DOMAIN, TAG, 'geolocate: HTTP %{public}d with %{public}d APs', resp.responseCode, aps.length);
        return null;
      }
      const reply = JSON.parse(resp.result as string) as GeolocateReply;
      if (reply.location === undefined || reply.accuracy === undefined) {
        return null;
      }
      const fix = new Fix();
      fix.latitude = reply.location.lat;
      fix.longitude = reply.location.lng;
      fix.accuracy = reply.accuracy;
      fix.wallMs = nowMs();
      /* Without a matching AP BeaconDB answers from the IP address, with a
       * city-sized accuracy. */
      fix.source = aps.length > 0 && reply.accuracy < 5000 ? 'wifi' : 'ip';
      hilog.info(DOMAIN, TAG, 'geolocate: %{public}s fix, %{public}d APs, accuracy %{public}d m',
        fix.source, aps.length, Math.round(fix.accuracy));
      return fix;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'geolocate failed: %{public}s', JSON.stringify(e));
      return null;
    } finally {
      client.destroy();
    }
  }

  /* Location::Marshalling, field for field (frameworks/base_module/source/location.cpp). */
  private sendLocation(req: Request, fix: Fix): void {
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    try {
      data.writeInterfaceToken(CALLBACK_DESCRIPTOR);
      data.writeDouble(fix.latitude);
      data.writeDouble(fix.longitude);
      data.writeDouble(0);              // altitude
      data.writeDouble(fix.accuracy);
      data.writeDouble(0);              // speed
      data.writeDouble(0);              // direction
      data.writeLong(fix.wallMs);       // timeStamp, ms since the epoch
      data.writeLong(bootNs());         // timeSinceBoot, ns (CLOCK_BOOTTIME)
      data.writeLong(0);                // additionSize
      data.writeInt(0);                 // additions: empty string16 vector
      data.writeBoolean(false);         // isFromMock
      data.writeInt(0);                 // isSystemApp
      data.writeDouble(0);              // altitudeAccuracy
      data.writeDouble(0);              // speedAccuracy
      data.writeDouble(0);              // directionAccuracy
      data.writeLong(0);                // uncertaintyOfTimeSinceBoot
      data.writeInt(NETWORK_TYPE);      // locationSourceType
      data.writeString(req.uuid);
      data.writeInt(0);                 // fieldValidity
      data.writeLong(0);                // poiInfo.timestamp
      data.writeInt(0);                 // poiInfo.poiArray size
      data.writeString('');             // NLP status: cellId
      data.writeString(fix.source);     // NLP status: locateType
      req.callback?.sendMessageRequest(RECEIVE_LOCATION_INFO_EVENT_V9, data, reply,
        new rpc.MessageOption(rpc.MessageOption.TF_ASYNC)).finally(() => {
        data.reclaim();
        reply.reclaim();
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'report: %{public}s', JSON.stringify(e));
      data.reclaim();
      reply.reclaim();
    }
  }

  private sendError(req: Request, code: number, message: string): void {
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    try {
      data.writeInterfaceToken(CALLBACK_DESCRIPTOR);
      data.writeInt(code);
      data.writeString(message);
      data.writeString(req.uuid);
      req.callback?.sendMessageRequest(RECEIVE_ERROR_INFO_EVENT, data, reply,
        new rpc.MessageOption(rpc.MessageOption.TF_ASYNC)).finally(() => {
        data.reclaim();
        reply.reclaim();
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'error report: %{public}s', JSON.stringify(e));
      data.reclaim();
      reply.reclaim();
    }
  }
}

class NlpStub extends rpc.RemoteObject {
  private engine: Engine;

  constructor(engine: Engine) {
    super(NLP_DESCRIPTOR);
    this.engine = engine;
  }

  onRemoteMessageRequest(code: number, data: rpc.MessageSequence, reply: rpc.MessageSequence,
    options: rpc.MessageOption): boolean | Promise<boolean> {
    const uid = rpc.IPCSkeleton.getCallingUid();
    if (uid !== LOCATION_SERVICE_UID) {
      hilog.warn(DOMAIN, TAG, 'refused code %{public}d from uid %{public}d', code, uid);
      return false;
    }
    try {
      data.readInterfaceToken();
      if (code === REQUEST_NETWORK_LOCATION) {
        const req = new Request();
        req.uuid = data.readString();
        req.intervalMs = data.readLong();
        data.readInt();                 // nlp request type
        req.callback = data.readRemoteObject();
        this.engine.add(req);
        return true;
      }
      if (code === REMOVE_NETWORK_LOCATION) {
        this.engine.remove(data.readString());
        return true;
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'bad request %{public}d: %{public}s', code, JSON.stringify(e));
    }
    return false;
  }
}

export default class NlpService extends ServiceExtensionAbility {
  private engine: Engine = new Engine();

  onCreate(want: Want): void {
    hilog.info(DOMAIN, TAG, 'created');
  }

  onConnect(want: Want): rpc.RemoteObject {
    hilog.info(DOMAIN, TAG, 'connected');
    return new NlpStub(this.engine);
  }

  onDisconnect(want: Want): void {
    hilog.info(DOMAIN, TAG, 'disconnected');
    this.engine.clear();
  }

  onDestroy(): void {
    this.engine.clear();
  }
}
