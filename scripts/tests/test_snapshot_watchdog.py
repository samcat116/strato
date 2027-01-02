#!/usr/bin/env python3
"""Executable design for #2163. No VM, daemon, clock or filesystem effects.

This models an epoch-aware guest with an independent expiry mechanism.
Stock QGA does not implement this protocol. See the live snapshot proposal.
"""
from dataclasses import dataclass
from itertools import product
import unittest


@dataclass(frozen=True)
class Owner:
    boot: int
    epoch: int


@dataclass
class Guest:
    """One VM incarnation. close() and freeze() serialize inside the guest."""
    boot: int = 1
    high_water: int = 0
    armed: Owner | None = None
    deadline: int = 0
    frozen: bool = False

    def arm(self, owner, now, deadline):
        if (self.armed or owner.boot != self.boot or owner.epoch <= self.high_water
                or now >= deadline or self.frozen):
            return False
        self.high_water = owner.epoch
        self.armed, self.deadline = owner, deadline
        return True

    def freeze(self, owner, now):
        if self.armed != owner or now >= self.deadline or self.frozen:
            return False
        self.frozen = True
        return True

    def close(self, owner):
        # A stale watchdog must never thaw a newer owner's filesystems.
        if (owner.boot != self.boot or owner.epoch < self.high_water
                or self.armed not in (None, owner) or (self.armed is None and self.frozen)):
            return False
        # Remember cancellation even if it overtakes the original arm.
        self.high_water = owner.epoch
        self.armed, self.frozen = None, False
        return True

    def tick(self, now):
        if self.armed and now >= self.deadline:
            self.close(self.armed)


@dataclass
class Journal:
    """Only acknowledged durable facts survive loss of the host worker."""
    owner: Owner
    armed: bool = False
    freeze_sent: bool = False
    frozen_ack: bool = False
    begin_sent: bool = False
    point_ack: bool = False
    thaw_ack: bool = False
    cancelled: bool = False
    rescued: bool = False
    job: str = 'idle'

    def may_release(self):
        if self.armed and not self.thaw_ack:
            return False
        return self.job in ('completed', 'failed') if self.begin_sent else self.job == 'idle'

    def may_publish(self):
        return (self.may_release() and not self.cancelled and not self.rescued
                and self.armed and self.freeze_sent
                and self.frozen_ack and self.point_ack and self.job == 'completed')

    def watchdog(self, guest, now, host_deadline):
        if self.armed and not self.thaw_ack and (self.cancelled or now >= host_deadline):
            self.rescued = True
            self.thaw_ack = guest.close(self.owner)


class WatchdogTests(unittest.TestCase):
    owner = Owner(1, 7)

    def test_crash_at_every_boundary(self):
        # Kill the worker at each yield. Only the independent timers keep running.
        def capture(journal, guest):
            journal.armed = True
            yield 'host armed'
            self.assertTrue(guest.arm(journal.owner, 0, 10))
            yield 'guest armed'
            journal.freeze_sent = True
            yield 'freeze in flight'
            self.assertTrue(guest.freeze(journal.owner, 1))
            yield 'freeze reply lost'
            journal.frozen_ack = True
            yield 'frozen'
            journal.begin_sent, journal.job = True, 'unknown'
            yield 'begin reply lost'
            journal.point_ack, journal.job = True, 'running'
            yield 'copying'
            self.assertTrue(guest.close(journal.owner))
            yield 'thaw reply lost'
            journal.thaw_ack = True
            yield 'thaw recorded'
            journal.job = 'completed'
            yield 'completion recorded'

        for cut, host_available in product(range(10), (False, True)):
            guest, journal = Guest(), Journal(self.owner)
            steps = capture(journal, guest)
            for _ in range(cut + 1):
                phase = next(steps)
            steps.close()
            with self.subTest(phase=phase, host_available=host_available):
                if host_available:
                    journal.watchdog(guest, now=5, host_deadline=5)
                    self.assertFalse(guest.frozen)
                guest.tick(10)
                self.assertFalse(guest.frozen)
                self.assertFalse(guest.freeze(journal.owner, 11))
                # Guest expiry alone proves nothing to the disconnected host.
                self.assertEqual(journal.may_release(), (host_available and cut < 5) or cut == 9)
                journal.watchdog(guest, now=11, host_deadline=5)  # host recovery
                self.assertTrue(journal.thaw_ack)
                self.assertEqual(journal.may_release(), cut < 5 or cut == 9)
                self.assertEqual(journal.may_publish(), phase == 'completion recorded')

    def test_cancellation_overtakes_arm(self):
        guest = Guest()
        journal = Journal(self.owner, armed=True, cancelled=True)
        journal.watchdog(guest, now=1, host_deadline=5)
        self.assertTrue(journal.may_release())
        self.assertFalse(guest.arm(self.owner, 2, 10))
        self.assertFalse(guest.freeze(self.owner, 3))

    def test_late_freeze_and_stale_watchdog(self):
        guest = Guest()
        self.assertTrue(guest.arm(self.owner, 0, 10))
        self.assertTrue(guest.close(self.owner))  # cancel before freeze arrives
        self.assertFalse(guest.freeze(self.owner, 2))
        self.assertFalse(guest.arm(self.owner, 2, 12))
        newer = Owner(1, 8)
        self.assertTrue(guest.arm(newer, 3, 13))
        self.assertTrue(guest.freeze(newer, 4))
        self.assertFalse(guest.close(self.owner))
        guest.tick(10)
        self.assertTrue(guest.frozen)
        guest.tick(13)
        self.assertFalse(guest.frozen)
        self.assertFalse(Guest(boot=2).arm(newer, 4, 12))

    def test_watchdog_thaw_does_not_certify_a_late_backup(self):
        guest = Guest()
        self.assertTrue(guest.arm(self.owner, 0, 10))
        self.assertTrue(guest.freeze(self.owner, 1))
        journal = Journal(self.owner, armed=True, freeze_sent=True, frozen_ack=True,
                          begin_sent=True, job='unknown')
        journal.watchdog(guest, now=5, host_deadline=5)
        self.assertFalse(journal.may_release())
        journal.point_ack, journal.job = True, 'completed'
        self.assertTrue(journal.may_release())
        self.assertFalse(journal.may_publish())

    def test_expiry_and_missing_evidence(self):
        guest = Guest()
        self.assertTrue(guest.arm(self.owner, 0, 10))
        self.assertFalse(guest.freeze(self.owner, 10))  # timer dispatch delayed
        for job, cancelled, point, thaw in product(
                ('idle', 'unknown', 'foreign', 'running', 'failed', 'completed'), (True, False),
                (True, False), (True, False)):
            journal = Journal(self.owner, armed=True, freeze_sent=True, frozen_ack=True,
                              begin_sent=True, point_ack=point, thaw_ack=thaw,
                              cancelled=cancelled, job=job)
            self.assertEqual(journal.may_release(), thaw and job in ('failed', 'completed'))
            self.assertEqual(journal.may_publish(), thaw and point and not cancelled and job == 'completed')


if __name__ == '__main__':
    unittest.main()
