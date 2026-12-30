import StratoShared
import Testing

@Suite("The address of an S3 gateway")
struct ObjectGatewayAddressTests {
    @Test(
        "Only an endpoint with a DNS name gives an address",
        arguments: [
            ("https://S3.example.com", ObjectGatewayAddress(host: "s3.example.com", port: 443)),
            ("http://s3.example.com.:7480/", ObjectGatewayAddress(host: "s3.example.com", port: 7480)),
            ("https://192.0.2.1", nil), ("https://[2001:db8::1]:443", nil), ("https://.", nil),
            ("s3.example.com", nil),
        ])
    func endpoints(endpoint: String, expected: ObjectGatewayAddress?) {
        #expect(ObjectGatewayAddress(endpoint) == expected)
    }
}
