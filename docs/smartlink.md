# SmartLink for iOS

SmartLink is an experimental remote connection option. Local FlexRadio operation on a trusted LAN or VPN works without a SmartLink account or app registration.

## Register the app

The app maintainer needs an authorized public native client ID from FlexRadio. An operator account alone is insufficient. The iOS callback differs from the Android callback. Ask the maintainer to register the following settings before signing in.

| Setting | Value |
| --- | --- |
| Issuer | `https://frtest.auth0.com/` |
| Callback URL | `io.github.rjairam.radeflex://frtest.auth0.com/ios/callback` |
| Client | Native, public, token endpoint authentication set to None |
| Grants | Authorization Code with PKCE S256, Refresh Token for remembered sessions |
| Scopes | `openid profile email` and `offline_access` for remembered sessions |
| ID tokens | RS256 with this app's public client ID as audience |

Use only a public client ID authorized for this app. Never enter a client secret or an account password in the client ID field. This build uses [Apple’s system browser authentication session](https://developer.apple.com/documentation/authenticationservices/authenticating-a-user-through-a-web-service) with [PKCE](https://auth0.com/docs/get-started/authentication-and-authorization-flow/authorization-code-flow-with-pkce). It does not include the Android build’s optional direct password grant.

## Pair at home

1. Register the radio in SmartSDR and run its [SmartLink network test](https://helpdesk.flexradio.com/hc/en-us/articles/27808005218203-How-to-Set-Up-SmartLink). The radio needs a public IPv4 address and a complete pair of TCP and UDP ports, both manually forwarded or both assigned through UPnP. NAT hole punching is unavailable.
2. With the iPhone on the radio’s trusted LAN, select **Settings → Audio Source → FlexRadio → SmartLink**. Enter the public client ID. Choose **Remember login on this iPhone** if desired, then **Sign in with SmartLink**. Select the radio by serial number.
3. Open **Pair on trusted LAN**, enter the radio’s private IPv4 address and tap **Read LAN certificate**. The app requests broker authorization, reads the certificate on TCP port 4994 and terminates the handshake without sending radio commands.
4. Verify the address and fingerprint before tapping **Pair**. You can also paste a SHA-256 fingerprint obtained independently from the same radio on its trusted LAN. If the certificate changes, verify it locally before replacing the pin. Never use a fingerprint obtained solely over the remote connection.
5. From another network, choose **Use saved login** if needed. Select the same radio, turn off **Allow transmit** for the first receive test and tap **Connect**. Each connection requests a new endpoint and handle from the broker. Confirm DAX reception and the intended slice before testing further.

For an independent check from a trusted computer on the radio’s LAN, replace `RADIO_LAN_IP` with its address. Some firmware requires broker authorization before the radio will present a certificate.

```sh
openssl s_client -connect RADIO_LAN_IP:4994 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256
```

## Privacy and verification

**DAX audio uses unencrypted UDP.** Broker and radio control use TLS. The app authenticates the broker using system certificate trust and verifies the radio against its paired leaf certificate. It accepts ID tokens only from the fixed HTTPS token endpoint with redirects disabled, checks their claims and sends them to the broker for validation.

Remembered sessions store a device-only refresh grant in Keychain. **Sign out and forget login** clears that local grant and the current session. Confirmed radio fingerprints remain available for later sessions.

Offline tests cover PKCE, callback checks, token claims, address and port selection, handle validation, and SHA-256 fingerprint formatting. Live sign-in, Keychain persistence, broker behavior, certificate pairing and remote audio still require verification on an iPhone with an authorized client and a registered radio.
