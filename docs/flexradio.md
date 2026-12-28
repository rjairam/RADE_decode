# FlexRadio on iPhone

This fork ports the [Android FlexRadio integration](https://github.com/rjairam/RADE_decode_Android/tree/feature/flexradio) to Swift. It targets FLEX-6000 and FLEX-8000 radios running SmartSDR v3 or later. It uses SmartSDR control and DAX audio directly. No Windows DAX driver, CAT bridge or virtual audio cable is required.

**Start in receive-only mode.** The iOS implementation has been tested with a simulated radio. Live RF output, meter accuracy, timing on a physical iPhone, firmware differences and SmartLink sign-in still need verification.

## Build and install

1. Open `FreeDV.xcodeproj` in Xcode 26.3 or later. Choose the **FreeDV** scheme and an iPhone running iOS 18.6 or later. The fork's bundle identifier is `io.github.rjairam.radeflex`.
2. Choose your own team under **Signing & Capabilities**. The upstream signing team has been removed. Build and run on the iPhone. Simulator builds use the upstream codec stub and disable FlexRadio PTT.
3. Allow local network access when prompted. Entering the radio address works with the default entitlements. For **Discover radios** on a physical iPhone, your App ID and provisioning profile must also have [Apple's multicast entitlement](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy#Multicast-operations). Once approved, set the target's **Code Signing Entitlements** to `Config/FlexDiscovery.entitlements`. Discovery listens for broadcasts on UDP 4992 for five seconds. Broadcasts generally stay within one subnet.

## Receive on the LAN

1. Stop the receiver before changing sources. Choose **Settings → Radio → Audio Source → FlexRadio → Local network**. Use a trusted LAN or VPN. The local SmartSDR protocol is unencrypted.
2. Enter the radio's IPv4 address and TCP port (normally 4992), or select a discovered radio. Leave **Allow transmit** off. The app remembers separate transmit preferences for local and SmartLink connections.
3. Choose the station you want to use.

   | Slice setting | Before connecting | What changes |
   | --- | --- | --- |
   | Independent | Have a free GUI slot and choose an unused DAX RX channel from 1 to 8. Tap the starting frequency to edit it in kHz. | The app reuses a slice restored to its own station or creates one. It requests the saved dial (initially 14.236 MHz), digital sideband and DAX channel. It removes only a slice it created and still owns. |
   | Shared slice 0–7 | In SmartSDR, find the numeric slice ID and its assigned DAX RX channel. The ID can differ from the slice letter. | The app binds to the existing station and initially leaves its frequency, mode and DAX assignment alone. Subsequent tuning and mode changes affect both clients. |

4. Tap **Connect**. Confirm the slice, frequency, mode and **DAX audio received**. In **Receiver**, tap **Start** to decode. The app converts DAX to the existing 8 kHz mono RADE input. The phone speaker or headphones play decoded speech.
5. If **Waiting for DAX audio** persists, check the selected channel, local network permission and UDP routing. The app advertises an ephemeral UDP port. It accepts LAN packets from the radio on source port 4991 or 4993. A silent DAX stream prevents PTT while leaving tuning available. After a control connection failure, check the radio and reconnect manually.

For remote operation see [SmartLink registration and certificate pairing](smartlink.md). It requires an authorized native client ID for the iOS callback. SmartLink protects the control connection with TLS. DAX audio still travels over unencrypted UDP.

## Tune and report

Tap the frequency in **Settings**, **Receiver** or **Stations**. Enter kHz with up to three decimal places, for example `14236.125` for 14.236125 MHz. Confirm the preview and tap **Set**. Tapping a station in **Stations** tunes to its reported frequency. The receiver's band activity list groups stations by kHz. The dial follows the radio's confirmed status, including changes in SmartSDR.

Tap the mode to select **Auto**, **DIGL** or **DIGU**. Auto uses DIGL below 10 MHz and DIGU at or above 10 MHz for RADE V1. Manual mode lasts until you select Auto or disconnect. Upstream currently disables experimental RADE V2. If enabled at build time, the FlexRadio default at connection is DIGU on every band.

FreeDV Reporter follows the confirmed dial when operating. Set your callsign, grid and reporting preference in Settings.

## Transmit checks

**Allow transmit is off by default.** Enabling it and connecting may claim DAX TX from another application. An independent station can select the TX slice and switch the transmit input to DAX. For a shared slice, select it for TX and enable DAX TX in SmartSDR first. Connecting alone never requests PTT or sets RF drive.

- Test first into a suitable dummy load at low power. Verify the dial, sideband, filter, selected antenna, radio timeout and local means of unkeying. A dropped network cannot guarantee remote unkeying.
- Check **RF power** before each over. This is the radio's drive setting in percent. The slider sends one change on release and waits for the reported value. The radio may recall a different setting on a band change. If a power change is unconfirmed, set it again or reconnect before transmitting.
- Start the receiver. Hold **HOLD TO TALK** and wait for **TRANSMITTING**. The app requires recent DAX samples, a matching TX route and a ready interlock. It starts sending paced 24 kHz DAX audio only after the radio confirms this station's transmission. Forward power in watts and SWR come from the radio's transmitter meters. Stale readings disappear.
- Release PTT to send the end-of-over frame. Confirm the radio returns to receive. The app requests immediate release on interruptions and closes a session after three minutes of continuous TX or loss of routing. **If release is unconfirmed, check and unkey the radio locally.**

## Developer verification

From the checkout on macOS with Xcode selected, run the host tests and unsigned device build.

```sh
swift test
xcodebuild -project FreeDV.xcodeproj -scheme FreeDV -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

The tests use loopback TCP/UDP and synthetic VITA packets. They cover independent and shared slices, silent and delayed replies, stream ownership, missed PTT confirmations, unconfirmed power, cleanup, DAX conversion, discovery and metering. SmartLink tests use synthetic broker and authentication data. No radio or account is needed.

Protocol references include the [SmartSDR API](https://github.com/flexradio/smartsdr-api-docs/wiki), [streams](https://github.com/flexradio/smartsdr-api-docs/wiki/TCPIP-stream), [interlock transitions](https://github.com/flexradio/smartsdr-api-docs/wiki/TCPIP-xmit) and [metering](https://github.com/flexradio/smartsdr-api-docs/wiki/Metering-Protocol). The Swift port follows the public Android fork's control, audio and SmartLink code and its test fixtures. The integration uses the project's [LGPL 2.1 license](../LICENSE). No proprietary radio SDK is bundled.
