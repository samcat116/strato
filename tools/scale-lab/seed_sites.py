import sys; sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from api import *
sites = every("/api/sites"); org = every("/api/organizations")[0]["id"]
print("organization", org, "sites", [s["name"] for s in sites])
for i in range(len(sites), int(sys.argv[1])):
    print(ok("POST", "/api/sites", {"name": f"site-{i+1}", "organizationId": org})["name"])
