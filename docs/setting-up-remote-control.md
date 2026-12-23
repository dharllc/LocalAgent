# Set up Remote Control on an iPhone

Remote Control is a web app you add to your iPhone's Home Screen. Your Mac runs the model and stores the chats. It is off until you turn it on, and zero retention chats never appear in it. Leave the Mac awake, online and running LocalAgent with a [chat model installed](adding-a-model.md).

## 1. Connect both devices to Tailscale

1. On the Mac, install the standalone [Tailscale for macOS](https://tailscale.com/docs/install/mac). Open it, enable the [Tailscale Network Extension](https://tailscale.com/docs/concepts/macos-sysext) when prompted, allow the VPN configuration, sign in and connect.
2. On the iPhone, install [Tailscale from the App Store](https://apps.apple.com/app/tailscale/id1470499037), allow the VPN configuration and sign in with the same account.
3. Open the [Tailscale device list](https://console.tailscale.com/admin/machines). If a device says **Needs approval**, [approve it](https://tailscale.com/docs/features/access-control/device-management/device-approval). Both devices must show as connected.

## 2. Enable private HTTPS

1. Open [Tailscale DNS settings](https://console.tailscale.com/admin/dns) and turn on **MagicDNS**.
2. Under **HTTPS Certificates**, choose **Enable HTTPS**. The Mac's Tailscale hostname becomes discoverable in [certificate records](https://tailscale.com/docs/how-to/set-up-https-certificates). Access to LocalAgent stays private.

## 3. Pair the Home Screen app

Pair only a device you trust. A paired browser can read saved chats, send messages, run tasks and approve individual tool calls. The Mac's existing permissions, including **Always Allow**, apply.

1. On the Mac, choose **LocalAgent > Remote Control…**, then **Enable**. Note the eight-digit code, which is valid for ten minutes, and click **Copy Address**.
2. On the iPhone, paste the full HTTPS address into Safari, including `:9443`. Leave the code alone.
3. Tap **Share > [Add to Home Screen](https://support.apple.com/guide/iphone/iphea86e5236/ios)**, turn on **Open as Web App** and tap **Add**.
4. Open LocalAgent from its new Home Screen icon, enter the code and tap **Pair iPhone**.

When pairing works you see **New chat** and your saved chats.

## 4. Send a test message

Tap **New chat**, choose **Chat**, select a model and send a short message. Wait for the reply and for the turn to finish. Keep Tailscale connected on both devices when you use it.

To revoke access, choose **LocalAgent > Remote Control… > Turn Off and Forget** on the Mac.

## Troubleshooting

**The address does not open.** Check that the Mac is awake, LocalAgent is open and Tailscale is connected on both devices. On the Mac, open **Remote Control…** and choose **Retry** if it is offered. Use the full address from **Copy Address**. The first HTTPS certificate can take a moment. If you use custom access rules, allow the iPhone to reach TCP port 9443 on the Mac.

**Pair iPhone seems to do nothing.** Look for **New chat** and your saved chats first. If the Mac still shows an unpaired browser, reopen **Remote Control…** for a new code and enter it in the Home Screen app.

**You entered the code in Safari, or need to pair again.** Safari and the Home Screen app have separate storage. On the Mac, choose **Turn Off and Forget**, then repeat step 3 from the Home Screen icon.
