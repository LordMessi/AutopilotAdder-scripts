# AutopilotAdder scripts

Device-side helper for the **AutopilotAdder** iOS app: shows a Windows PC's **Autopilot hardware hash** as QR codes, so the app can register the PC for **classic Windows Autopilot** in Intune. No USB stick, no CSV.

## Use it during Windows setup (OOBE)

1. On the first setup screen, press **Shift+F10** (on some laptops **Fn+Shift+F10**).
2. Make sure the PC is online, then type:

   ```
   powershell "irm https://ap.lshort.dk|iex"
   ```

   On a Windows desktop instead of setup, the script needs administrator rights: it offers to restart itself as administrator (Windows asks for permission). At setup, Shift+F10 is already administrator.

3. The hash appears as QR codes side by side (usually two), with short instructions. Point the app at them: it reads them in any order.
4. In AutopilotAdder, scan until every part is in, choose the group tag, and import.
5. When the app says **Profile assigned**, press **Reboot** (or **R**) on the PC and confirm. Setup restarts with your Autopilot profile. **Esc** closes the window without rebooting.

## What it does, and doesn't

- Reads the hash from `MDM_DevDetail_Ext01.DeviceHardwareData` (the same source as `Get-WindowsAutopilotInfo`) and the serial number from `Win32_BIOS`.
- Compresses the hash and splits it over QR codes. Format:
  `aphash:/1/?sn=<serial>&p=<i>/<n>&id=<run id>&crc=<crc32>&data=<chunk>`. The chunks, joined, are base64(gzip(hash)).
- **Never** writes the hash to disk and **never** sends it anywhere. The only network access is downloading this script.
- Needs nothing installed: Windows PowerShell 5.1 as shipped with Windows.

Treat the QR codes like the hash itself: don't post photos of them.

## Technician access (for admins): `New-AutopilotAdderRole.ps1`

Technicians don't need **Intune Administrator**. Intune permissions can't go in an Entra custom role (they live in Intune's own role-based access control), so this script sets up least privilege the Intune way, and can be run again safely:

- an Entra security group, **AutopilotAdder Technicians** (add members with `-Members`);
- an Intune custom role, **AutopilotAdder Technician**: *Enrollment programs* read/create/update/sync devices and assign user, device association where the tenant offers it, and *Device configurations* read. It can't delete devices or change profiles;
- the role assigned to the group for all devices;
- the group assigned to the AutopilotAdder enterprise application (for *Assignment required = Yes*; groups need Entra ID P1).

The permission IDs are looked up in your tenant by their names and printed before anything is created. `-WhatIf` shows what would happen without changing anything.

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
.\New-AutopilotAdderRole.ps1 -Members tech1@contoso.com, tech2@contoso.com
```

Sign-in is an interactive browser sign-in: no Windows account broker (WAM), no device code. Tokens are kept for the PowerShell session only. Run it as an Intune Administrator plus Cloud Application Administrator (or a Global Administrator). An administrator must have approved AutopilotAdder in the tenant first.

## License

MIT, see [LICENSE](LICENSE). Includes a port of the [QR Code generator library](https://www.nayuki.io/page/qr-code-generator-library) by Project Nayuki (MIT); its notice is kept in the script.
