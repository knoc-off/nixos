# Public IPv4 addresses, by host. The counterpart of tailnet.nix for the few
# places that must reach a host from outside the tailnet without DNS, e.g. a
# client that has to find the Headscale control server (oink) before it can
# resolve anything under niko.ink.
#
# Must match the public A records; a stale entry is a silent outage rather
# than an eval error. Verified 2026-11-21 (headscale.niko.ink).
{
  oink = "157.90.17.55";
}
