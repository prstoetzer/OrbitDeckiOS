# China mainland — OrbitDeck 1.1

Since November 16, 2026, App Store Connect keeps China mainland regulations on a new **App Compliance** page (the app → sidebar **General → App Compliance**). ICP, game licenses and medical-device declarations moved there from App Information. Every app available in China mainland must also answer two new declarations. **Deadline for existing apps: January 31, 2027**; new submissions are checked at review.

Statuses: Missing Info → Pending Verification → Active (or Verification Failed). An app that isn't verified is still released everywhere else; it just isn't available on the China mainland storefront.

Sources: [App Store Connect release notes, Nov 16, 2026](https://developer.apple.com/help/app-store-connect/release-notes/), [View China mainland compliance information](https://developer.apple.com/help/app-store-connect/manage-compliance-information/view-china-mainland-compliance-information).

## 1. AI-Generated or Synthetic Content (AIGC): **No**

Apple's examples are AI chatbots, image or video generation, and voice or face alteration. A "Yes" requires a CAC-approved LLM/algorithm filing number (and a provider authorization for third-party models).

OrbitDeck's only machine-learning component is **DeepCW**, an on-device Core ML model that *recognizes* Morse code in received audio and prints the letters it hears. It generates no content, synthesizes no voice or image, and has no chatbot. Answer **No**.

## 2. Security Assessment: **No**

Apple's examples of features that need a security assessment are distributing AI-generated or synthetic content and **end-to-end encrypted instant messaging (EIM)**.

OrbitDeck has neither. APRS messages are plain-text amateur-radio traffic: transmitted in the clear, unencrypted, as amateur rules require. The DX cluster and telnet console are plain text, too. Answer **No**.

Steps for each declaration: **Edit** → choose **No** → **Save** (status becomes Pending Verification).

## 3. ICP filing number: decide whether to stay in China mainland

China mainland requires an **App ICP Filing Number** for apps that connect to the internet (OrbitDeck fetches CelesTrak, AMSAT, hams.at, Open-Meteo, PSKReporter, APRS-IS and more). The number is issued by China's MIIT through a provider in China and normally requires a Chinese legal entity or a local agent with servers or a business presence there. An individual US developer generally can't obtain one directly. Without it, the app can't be listed in China mainland (developers report apps passing review but disappearing from that storefront).

Options:

1. **Remove China mainland from availability (recommended unless you have an ICP number).** App Store Connect → the app → **Pricing and Availability → Country or Region Availability → Edit** → uncheck **China mainland** → Done. Existing users there keep the app, but they won't get updates from the store and it can't be downloaded there. The AIGC and Security Assessment declarations then don't apply; answering them **No** anyway is harmless and avoids warning banners.
2. **Stay in China mainland.** Get an App ICP Filing Number (through a filing agent), enter it on **App Compliance → ICP**, and answer the two declarations **No**. Allow weeks for the ICP filing; it has to be in place by January 31, 2027 for the app to remain listed.

Either way, Hong Kong, Macao and Taiwan are separate storefronts and are not affected.

## Other new account-level items

- **China mainland identification (Anti Telecom Fraud Law)** applies only to organizations based in China mainland (D-U-N-S, USCI). Not applicable to you.
- **App Review contact phone** must now be in international format, e.g. `+1 555 555 0100` (App Store Connect release notes, Aug 19, 2026).
