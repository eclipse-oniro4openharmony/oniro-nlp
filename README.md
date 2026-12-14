# Oniro network location provider

A network location provider (NLP) for OpenHarmony. Open OpenHarmony has the
slot for one but ships none: the location service (`lbsservice_network`)
connects to the bundle and ability named by `const.location.nlp_service_name`
and `const.location.nlp_ability_name`, and on HarmonyOS closed HMS code fills
it. This app fills it with [BeaconDB](https://beacondb.net), an
MLS-compatible geolocation service with open data.

* Nearby WiFi access points (BSSID, signal, frequency) go to
  `https://api.beacondb.net/v1/geolocate`; with `considerIp` BeaconDB falls
  back to the public IP address when none of them is known (city-level).
* Networks whose SSID ends in `_nomap` are never sent.
* The location service only asks while the location switch is on, and the
  app answers only the location service's uid.
* One query at a time, at most every 30 s, and a position is reused for
  5 min while the set of access points is unchanged.

Apps get the result through the normal location API (source type NETWORK),
and the GNSS service takes it as a reference position for assisted fixes.

## Device side

* `const.location.nlp_service_name=org.oniroproject.nlp` and
  `const.location.nlp_ability_name=NlpService`.
* A system app at apl `system_basic` (`GET_WIFI_PEERS_MAC`, else the scan
  results carry random BSSIDs), with `AllowAppUsePrivilegeExtension` in its
  provision profile (a `service` extension is a privileged extension).
* OpenHarmony 7.0 needs a location_network fix: NetworkCallbackHost must
  reset the calling identity before it forwards a fix to the locator, which
  otherwise refuses it ("check system permission failed").

## Build

`hvigorw assembleHap --mode module -p product=default --no-daemon`, then sign
at `system_basic` with `AllowAppUsePrivilegeExtension`, for example
`oniro-app sign --apl system_basic --app-privilege-capabilities
AllowAppUsePrivilegeExtension .` before building.

Logs: `hilog | grep OniroNlp` (domain 0x2564).
