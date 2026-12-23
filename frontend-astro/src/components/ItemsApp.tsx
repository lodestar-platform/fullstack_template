/**
 * The items island: the list and the create or edit form, with the providers they need.
 *
 * @packageDocumentation
 */

import React, { useState, type JSX } from 'react';

import { GlobalProviders } from '@/components/global-providers';
import { ItemForm } from '@/features/items/components/ItemForm';
import { ItemList } from '@/features/items/components/ItemList';
import type { components } from '@/lib/api/types.gen';

type ItemResponse = components['schemas']['ItemResponse'];

/**
 * Renders the item list beside the form. A click on Edit puts that item into the form.
 *
 * @returns The items view.
 *
 * @public
 */
export default function ItemsApp(): JSX.Element {
  const [editingItem, setEditingItem] = useState<ItemResponse | null>(null);

  return (
    <GlobalProviders>
      <div className="grid grid-cols-1 lg:grid-cols-3 gap-6">
        <div className="lg:col-span-2">
          <ItemList onEdit={setEditingItem} />
        </div>
        <div>
          <ItemForm editingItem={editingItem} onCancelEdit={() => setEditingItem(null)} />
        </div>
      </div>
    </GlobalProviders>
  );
}
