use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use tokio::sync::watch;
use uuid::Uuid;

#[derive(Default)]
pub(crate) struct Watches(Mutex<HashMap<Uuid, watch::Sender<()>>>);

impl Watches {
    pub(crate) fn open(self: &Arc<Self>, id: Uuid) -> Watch {
        let mut watches = self.0.lock().expect("watch mutex");
        let sender = watches.entry(id).or_insert_with(|| watch::Sender::new(()));
        Watch {
            owner: Arc::clone(self),
            id,
            updates: sender.subscribe(),
        }
    }

    pub(crate) fn changed(&self, id: Uuid) {
        if let Some(sender) = self.0.lock().expect("watch mutex").get(&id) {
            sender.send_replace(());
        }
    }
}

pub(crate) struct Watch {
    owner: Arc<Watches>,
    pub(crate) id: Uuid,
    pub(crate) updates: watch::Receiver<()>,
}

impl Watch {
    pub(crate) async fn written(&mut self) {
        if self.updates.changed().await.is_ok() {
            self.updates.mark_changed();
        }
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        let mut watches = self.owner.0.lock().expect("watch mutex");
        if watches[&self.id].receiver_count() == 1 {
            watches.remove(&self.id);
        }
    }
}
