"use client";

import { useRef, useState, useTransition } from "react";
import { toast } from "sonner";
import { ActionForm } from "@/components/ui/action-form";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Field, FieldDescription, FieldGroup, FieldLabel } from "@/components/ui/field";
import { selectLabel } from "@/lib/utils";
import { sendBulkCustomEmail, sendBulkPasswordReset, type BulkMailState } from "./actions";

type Option = { id: string; name: string };

const CUSTOM_AUDIENCES: Option[] = [
  { id: "parents", name: "Parents" },
  { id: "players", name: "Players" },
];
const PASSWORD_AUDIENCES: Option[] = [{ id: "parents", name: "Parents" }];

function OptionSelect({
  name,
  label,
  options,
  defaultValue,
  placeholder,
}: {
  name: string;
  label: string;
  options: Option[];
  defaultValue?: string;
  placeholder: string;
}) {
  return (
    <Field>
      <FieldLabel htmlFor={name}>{label}</FieldLabel>
      <Select name={name} defaultValue={defaultValue} required>
        <SelectTrigger id={name} className="w-full">
          <SelectValue placeholder={placeholder}>{selectLabel(options, placeholder)}</SelectValue>
        </SelectTrigger>
        <SelectContent>
          {options.map((o) => (
            <SelectItem key={o.id} value={o.id}>
              {o.name}
            </SelectItem>
          ))}
        </SelectContent>
      </Select>
    </Field>
  );
}

// Every send goes through a confirm step: one click emails a whole centre.
function BulkSendForm({
  action,
  audiences,
  batches,
  submitLabel,
  describe,
  children,
}: {
  action: (prev: BulkMailState, formData: FormData) => Promise<BulkMailState>;
  audiences: Option[];
  batches: Option[];
  submitLabel: string;
  describe: (audience: string, batch: string) => string;
  children?: React.ReactNode;
}) {
  const formRef = useRef<HTMLFormElement>(null);
  const [pendingForm, setPendingForm] = useState<FormData | null>(null);
  const [error, setError] = useState<string>();
  const [sending, startTransition] = useTransition();

  const batchOptions = [{ id: "all", name: "All batches" }, ...batches];
  const nameOf = (options: Option[], id: FormDataEntryValue | null) =>
    options.find((o) => o.id === id)?.name ?? "";

  function confirmSend() {
    const formData = pendingForm;
    if (!formData) return;
    startTransition(async () => {
      const state = await action(undefined, formData);
      setPendingForm(null);
      if (state?.error) {
        setError(state.error);
        toast.error(state.error);
        return;
      }
      setError(undefined);
      const r = state?.result;
      if (r) {
        if (r.failed === 0) toast.success(`Sent to ${r.sent} recipient${r.sent === 1 ? "" : "s"}.`);
        else toast.warning(`Sent ${r.sent} of ${r.total}. ${r.failed} failed — see Email Analytics.`);
      }
      formRef.current?.reset();
    });
  }

  return (
    <>
      <ActionForm ref={formRef} action={setPendingForm} className="max-w-xl">
        <FieldGroup>
          <OptionSelect
            name="audience"
            label="Send to"
            options={audiences}
            defaultValue={audiences.length === 1 ? audiences[0].id : undefined}
            placeholder="Select recipients"
          />
          <OptionSelect
            name="batchId"
            label="Batch"
            options={batchOptions}
            defaultValue="all"
            placeholder="All batches"
          />
          {children}
          {error && <FieldDescription className="text-destructive">{error}</FieldDescription>}
        </FieldGroup>
        <Button type="submit" className="mt-6" disabled={sending}>
          {submitLabel}
        </Button>
      </ActionForm>

      <Dialog open={pendingForm !== null} onOpenChange={(open) => !open && !sending && setPendingForm(null)}>
        <DialogContent className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>Confirm bulk send</DialogTitle>
            <DialogDescription>
              {pendingForm &&
                describe(
                  nameOf(audiences, pendingForm.get("audience")).toLowerCase(),
                  nameOf(batchOptions, pendingForm.get("batchId") || "all")
                )}
              {sending && " Sending — keep this page open, it can take a few minutes."}
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setPendingForm(null)} disabled={sending}>
              Cancel
            </Button>
            <Button onClick={confirmSend} disabled={sending}>
              {sending ? "Sending..." : "Send"}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}

export function BulkMailForms({ batches }: { batches: Option[] }) {
  return (
    <Tabs defaultValue="custom">
      <TabsList>
        <TabsTrigger value="custom">Custom Email</TabsTrigger>
        <TabsTrigger value="passwords">Send Passwords</TabsTrigger>
      </TabsList>

      <TabsContent value="custom" className="pt-4">
        <BulkSendForm
          action={sendBulkCustomEmail}
          audiences={CUSTOM_AUDIENCES}
          batches={batches}
          submitLabel="Send Email"
          describe={(audience, batch) =>
            `This emails every active ${audience === "players" ? "player with an email on file" : "parent"} in ${batch}.`
          }
        >
          <Field>
            <FieldLabel htmlFor="subject">Title</FieldLabel>
            <Input id="subject" name="subject" maxLength={200} required />
          </Field>
          <Field>
            <FieldLabel htmlFor="body">Email Body</FieldLabel>
            <Textarea id="body" name="body" rows={10} maxLength={10000} required />
          </Field>
        </BulkSendForm>
      </TabsContent>

      <TabsContent value="passwords" className="pt-4">
        <BulkSendForm
          action={sendBulkPasswordReset}
          audiences={PASSWORD_AUDIENCES}
          batches={batches}
          submitLabel="Send Password Links"
          describe={(_audience, batch) =>
            `Every active parent in ${batch} gets a one-time link to set a new password. Their current password keeps working until they use it.`
          }
        />
      </TabsContent>
    </Tabs>
  );
}
