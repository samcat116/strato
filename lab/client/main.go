// Unmodified go-spiffe client: prints each SVID it is given.
package main

import (
	"context"
	"fmt"

	"github.com/spiffe/go-spiffe/v2/workloadapi"
)

type watcher struct{}

func (watcher) OnX509ContextUpdate(c *workloadapi.X509Context) {
	s := c.DefaultSVID()
	fmt.Println("CLIENT", s.ID, "serial", s.Certificates[0].SerialNumber, "bundles", c.Bundles.Len())
}
func (watcher) OnX509ContextWatchError(err error) { fmt.Println("CLIENT error", err) }

func main() { panic(workloadapi.WatchX509Context(context.Background(), watcher{})) }
