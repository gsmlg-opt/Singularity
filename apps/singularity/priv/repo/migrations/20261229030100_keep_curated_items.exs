defmodule Singularity.Repo.Migrations.KeepCuratedItems do
  use Ecto.Migration

  def up do
    execute """
    INSERT INTO item_sources(item_id, source_id, added_at, inserted_at, updated_at)
    SELECT i.id, NULL, now(), now(), now() FROM items i
    WHERE i.instruction IS NOT NULL OR i.deprecated_at IS NOT NULL
       OR EXISTS (SELECT FROM item_labels l WHERE l.item_id=i.id AND l.origin='manual')
    ON CONFLICT (item_id, source_id) DO UPDATE SET removed_at=NULL, updated_at=now()
    """

    execute """
    UPDATE items i SET removal_due_at=NULL WHERE i.removal_due_at IS NOT NULL
    AND EXISTS (SELECT FROM item_sources s WHERE s.item_id=i.id AND s.removed_at IS NULL)
    """
  end

  # Retention is intentionally sticky. Never discard manual ownership on downgrade.
  def down, do: :ok
end
