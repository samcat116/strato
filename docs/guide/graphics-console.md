# Graphics Console

The graphics console gives a VM a virtual display and streams it to the
browser, with keyboard and mouse. Use it when the guest has to draw something
the serial console cannot show: an OS installer booted from an ISO, Windows
Setup, a desktop environment, or a panic before the login prompt. It is opt-in
and chosen when the VM is created.

## Create a VM with a display

In the create-VM dialog, open **Compute & Storage** and check **Graphics
console** under **Virtual hardware**. Over the API, set `graphicsConsole` on
the create request:

```bash
curl -X POST https://strato.example.com/api/vms \
  -H "Authorization: Bearer $STRATO_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
        "name": "ubuntu-desktop",
        "imageId": "…",
        "projectId": "…",
        "networkId": "…",
        "cpu": 2,
        "memory": 4294967296,
        "disk": 53687091200,
        "graphicsConsole": true
      }'
```

Then start the VM and open its **Display** tab.

::: warning This cannot be changed later
The display device is part of the machine the VM is created with. A VM created
without a display cannot gain one, and one created with a display cannot drop
it. Create a new VM instead. The same is true of Secure Boot and the vTPM.
:::

## What the VM gets

- A **standard VGA** adapter on x86 (`virtio-gpu` on arm64). VGA shows output
  from before any guest driver has loaded: firmware, the boot loader, an
  installer, a blue screen.
- A **USB tablet** and a **USB keyboard**. The tablet reports absolute pointer
  positions, so the guest's cursor tracks yours.
- A **VNC server on a Unix socket** in the VM's own directory on the
  hypervisor node. Nothing listens on the network.

The serial console keeps working on the same VM at the same time. Opening one
does not disconnect the other, and several people can watch the same display
at once.

## Send Ctrl+Alt+Del

Browsers intercept Ctrl+Alt+Del before a web page sees it, so the Display tab
has a **Ctrl+Alt+Del** button that sends it to the guest.

## Requirements

- **QEMU.** The API rejects `graphicsConsole` for any other hypervisor.
- **A control-plane replica holding the VM's agent socket.** Console traffic
  rides the agent's WebSocket, which lives on exactly one replica. Opening the
  display on another replica returns `503`; retrying through the service
  resolves it. The serial console has the same limitation.

## Security model

There is no VNC password, by design. The VNC server binds a Unix socket in the
VM's directory, never a TCP port, so reaching it directly requires access to
the hypervisor node's filesystem. From outside, the only path is the control
plane, which requires:

- an authenticated session, or an API key whose restriction includes
  `vm:viewConsole`, and
- the `vm:viewConsole` permission on that VM.

A console session is single-use, expires after 60 seconds if unused, and is
bound to the VM and the user it was minted for. An open console closes within
about 15 seconds when the user loses the permission, signs out, or the API key it
was opened with is revoked.

## Limitations

- **No clipboard sharing** between your computer and the guest.
- **No audio and no GPU acceleration.** The console is for reaching a machine,
  not for using it as a workstation.
- **A busy screen costs bandwidth.** The framebuffer is relayed through the
  agent's WebSocket. An idle desktop is nearly free; a guest playing video is
  not a good fit.
