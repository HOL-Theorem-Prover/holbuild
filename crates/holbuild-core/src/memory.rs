/// The default charge applies to every child and does not depend on its theory.
const DEFAULT_CHARGE_MIB: u64 = 3072;
pub const MIB: u64 = 1 << 20;
pub const STARTUP_SECONDS: u64 = 30;

#[derive(Default)]
pub struct HostMemory {
    pub total: Option<u64>,
    pub available: Option<u64>,
}

impl HostMemory {
    /// With no live reading, reserve the entire heap limit plus its overhead.
    #[must_use]
    pub fn default_charge(&self, max_heap_mib: Option<u64>) -> Option<u64> {
        if self.available.is_some() {
            Some(
                max_heap_mib
                    .unwrap_or(DEFAULT_CHARGE_MIB)
                    .min(DEFAULT_CHARGE_MIB),
            )
        } else {
            max_heap_mib.map(|heap| heap + 1024)
        }
    }

    #[must_use]
    pub fn default_budget(&self) -> Option<u64> {
        self.total.map(|total| total.saturating_sub(reserve(total)))
    }
}

#[derive(Default)]
pub struct Reservations {
    pub reserved: u64,
    pub starting: u64,
}

pub struct CgroupMemory {
    pub limit: u64,
    pub headroom: i128,
}

#[derive(Clone, Copy)]
pub enum Admission {
    Start,
    OverBudget,
    OverCgroup(u64),
    BudgetWait,
    CgroupWait(i128),
    HostWait { available: u64, margin: u64 },
}

#[must_use]
pub fn memory_admission(
    charge: u64,
    budget: u64,
    host: &HostMemory,
    cgroup: Option<CgroupMemory>,
    leases: &Reservations,
) -> Admission {
    if charge > budget {
        return Admission::OverBudget;
    }
    if charge > budget.saturating_sub(leases.reserved) {
        return Admission::BudgetWait;
    }
    if let Some(cgroup) = cgroup {
        if charge > cgroup.limit {
            return Admission::OverCgroup(cgroup.limit);
        }
        let needed = i128::from(charge) + i128::from(leases.starting);
        if cgroup.headroom < needed {
            return Admission::CgroupWait(cgroup.headroom);
        }
    }
    if leases.reserved > 0
        && let (Some(total), Some(available)) = (host.total, host.available)
    {
        let margin = reserve(total).min(total.saturating_sub(budget).max(1024 * MIB));
        let needed = u128::from(charge) + u128::from(margin) + u128::from(leases.starting);
        if u128::from(available) < needed {
            return Admission::HostWait { available, margin };
        }
    }
    Admission::Start
}

fn reserve(total: u64) -> u64 {
    (total / 4).clamp(1024 * MIB, 30 * 1024 * MIB)
}
