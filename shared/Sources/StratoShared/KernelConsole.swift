/// Console arguments for a directly booted kernel, in guest command-line order.
/// The control plane normalizes baud rates. The QEMU driver only appends
/// missing arguments when it renders the domain.
public enum KernelConsole {
    public static let arguments = [
        "console=tty0",
        "console=ttyS0,115200",
        "console=ttyAMA0,115200",
        "console=hvc0",
    ]
}
