"""One CA, one server certificate and one certificate per simulated agent."""
import datetime, os, sys, pathlib
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization as ser
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID, ExtendedKeyUsageOID as EKU
out, count = pathlib.Path(sys.argv[1]), int(sys.argv[2])
now = datetime.datetime.now(datetime.timezone.utc)
name = x509.Name([x509.NameAttribute(NameOID.ORGANIZATION_NAME, "strato-scale")])
pem = ser.Encoding.PEM
def key_bytes(k): return k.private_bytes(pem, ser.PrivateFormat.PKCS8, ser.NoEncryption())
def write(p, k, chain):
    p.with_suffix(".key").write_bytes(key_bytes(k)); p.with_suffix(".pem").write_bytes(chain)
def make(sans, ca=None, cakey=None):
    k = ec.generate_private_key(ec.SECP256R1()); is_ca = ca is None
    b = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(k.public_key())
         .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(hours=1))
         .not_valid_after(now + datetime.timedelta(days=5))
         .add_extension(x509.BasicConstraints(is_ca, None), True)
         .add_extension(x509.SubjectKeyIdentifier.from_public_key(k.public_key()), False)
         .add_extension(x509.SubjectAlternativeName(sans), False)
         .add_extension(x509.KeyUsage(not is_ca, False, False, False, False, is_ca, is_ca, False, False), True))
    if not is_ca:
        b = (b.add_extension(x509.ExtendedKeyUsage([EKU.SERVER_AUTH, EKU.CLIENT_AUTH]), False)
              .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(cakey.public_key()), False))
    return k, b.sign(cakey or k, hashes.SHA256())
uri = x509.UniformResourceIdentifier
if (out / "ca.key").exists():
    cakey = ser.load_pem_private_key((out / "ca.key").read_bytes(), None)
    ca = x509.load_pem_x509_certificate((out / "ca.pem").read_bytes())
    if ca.not_valid_after_utc - now < datetime.timedelta(days=2):
        for f in out.iterdir(): f.unlink()
        ca = None
else: ca = None
if ca is None:
    cakey, ca = make([uri("spiffe://strato.local")]); write(out / "ca", cakey, ca.public_bytes(pem))
    k, c = make([uri("spiffe://strato.local/control-plane"), x509.DNSName("localhost")], ca, cakey)
    write(out / "control-plane", k, c.public_bytes(pem))
for i in range(1, count + 1):
    n = f"sim-{i:05d}"
    if not (out / f"{n}.pem").exists():
        k, c = make([uri(f"spiffe://strato.local/agent/{n}")], ca, cakey); write(out / n, k, c.public_bytes(pem))
os.chmod(out, 0o755)
for f in out.iterdir(): os.chmod(f, 0o644)
