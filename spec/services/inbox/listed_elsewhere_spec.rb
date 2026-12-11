# frozen_string_literal: true

require 'rails_helper'

# What:  Inbox::ListedElsewhere, the one owner of "which inbox rows are shown in a
#        place of their own instead of the lists of the notifications": a row about
#        a conversation, in every organisation.
# Why:   the two lists, their counts, the bulk actions and the banner all leave such
#        a row out. Asked in one place they cannot disagree about which rows those
#        are.
# How:   one reader with a row about a ticket and a row about a conversation in two
#        organisations.
RSpec.describe Inbox::ListedElsewhere, :ci_guard do
  let(:nord) { create(:organisation, :conversations_enabled, name: 'Nord GmbH') }
  let(:sued) { create(:organisation, name: 'Süd GmbH') }
  let(:reader) { create(:user) }
  let(:author) { create(:user) }

  after { ActsAsTenant.current_tenant = nil }

  def in_org(org, &) = ActsAsTenant.with_tenant(org, &)

  # One unread row about a ticket and one about a conversation, as [ticket row, conversation row].
  def mix_in(org)
    Prosopite.pause do
      project = in_org(org) do
        create(:membership, user: reader, organisation: org, role: create(:admin_role, organisation: org), active: true)
        create(:project, organisation: org)
      end
      [unread_ticket_rows(recipient: reader, project: project, count: 1).first,
       unread_conversation_rows(organisation: org, recipient: reader, author: author).first.first]
    end
  end

  def rows_of(org)
    Notification.where(recipient_id: reader.id, organisation_id: org.id)
  end

  it 'names the type of a row about a conversation, and nothing else' do
    expect(described_class::TYPES).to eq([Notification::CONVERSATION_TYPE])
    expect(described_class::TYPES).to be_frozen
  end

  describe '.organisation_ids' do
    it 'answers every organisation given, and reads nothing for it' do
      organisations = [nord, sued]

      statements = capture_sql do
        expect(described_class.organisation_ids(organisations: organisations)).to eq([nord.id, sued.id])
      end

      expect(statements).to be_empty
    end

    it 'answers nothing for no organisation' do
      expect(described_class.organisation_ids(organisations: [])).to eq([])
    end
  end

  describe '.in?' do
    it 'is true for every organisation, and false for none' do
      expect(described_class.in?(nord)).to be(true)
      expect(described_class.in?(sued)).to be(true)
      expect(described_class.in?(nil)).to be(false)
    end
  end

  describe '.without' do
    it 'leaves the row about a conversation out where the organisation is among the ids, and keeps the ticket' do
      ticket_row, conversation_row = mix_in(nord)

      kept = in_org(nord) { described_class.without(rows_of(nord), organisation_ids: [nord.id]).pluck(:id) }

      expect(kept).to eq([ticket_row.id])
      expect(in_org(nord) { rows_of(nord).pluck(:id) }).to contain_exactly(ticket_row.id, conversation_row.id)
    end

    it 'keeps the row about a conversation of an organisation that is not among the ids' do
      ticket_row, conversation_row = mix_in(sued)

      kept = in_org(sued) { described_class.without(rows_of(sued), organisation_ids: [nord.id]).pluck(:id) }

      expect(kept).to contain_exactly(ticket_row.id, conversation_row.id)
    end

    it 'decides row by row above the organisations' do
      nord_ticket, nord_conversation = mix_in(nord)
      sued_ticket, sued_conversation = mix_in(sued)

      kept = ActsAsTenant.without_tenant do
        described_class.without(Notification.where(recipient_id: reader.id), organisation_ids: [nord.id]).pluck(:id)
      end

      expect(kept).to contain_exactly(nord_ticket.id, sued_ticket.id, sued_conversation.id)
      expect(kept).not_to include(nord_conversation.id)
    end

    it 'hands the relation back untouched when no organisation is named' do
      ActsAsTenant.without_tenant do
        relation = Notification.where(recipient_id: reader.id)

        expect(described_class.without(relation, organisation_ids: [])).to equal(relation)
      end
    end

    # The column allows no NULL today. The condition is written for one all the
    # same: a row without a type is no row about a conversation, and a plain
    # NOT (type = ... AND organisation = ...) would drop it.
    it 'keeps a row without a type' do
      one_row = Notification.sanitize_sql_array(
        ['(SELECT CAST(NULL AS varchar) AS notifiable_type, CAST(? AS uuid) AS organisation_id) notifications', nord.id]
      )

      kept, naive = ActsAsTenant.without_tenant do
        typeless = Notification.from(one_row)
        [described_class.without(typeless, organisation_ids: [nord.id]).count,
         typeless.where.not(notifiable_type: Notification::CONVERSATION_TYPE, organisation_id: nord.id).count]
      end

      expect(kept).to eq(1)
      expect(naive).to eq(0)
    end

    it 'compares the type in a way that never answers NULL' do
      sql = ActsAsTenant.without_tenant { described_class.without(Notification.all, organisation_ids: [nord.id]).to_sql }

      expect(sql).to include('IS NOT DISTINCT FROM')
    end
  end

  describe '.row?' do
    it 'is true for a row about a conversation in every organisation, and for no other row' do
      nord_ticket, nord_conversation = mix_in(nord)
      sued_ticket, sued_conversation = mix_in(sued)

      answers = [nord_ticket, nord_conversation, sued_ticket, sued_conversation].map do |row|
        in_org(row.organisation) { described_class.row?(row) }
      end

      expect(answers).to eq([false, true, false, true])
    end

    it 'does not load the organisation of the row' do
      _ticket, conversation_row = mix_in(sued)
      row = in_org(sued) { Notification.find(conversation_row.id) }

      statements = capture_sql { expect(described_class.row?(row)).to be(true) }

      expect(statements).to be_empty
    end
  end

  # The number at "Mitteilungen" and the rows a list shows are two answers to one
  # question. They are asked of two owners; this holds them together.
  describe 'the notifications number of Notifications::UnreadSplit' do
    it 'counts the unread rows this owner leaves in the list, in every organisation' do
      [nord, sued].each do |org|
        mix_in(org)
        Current.reset

        split, listed = Prosopite.pause do
          in_org(org) do
            ids = described_class.organisation_ids(organisations: [org])
            [Notifications::UnreadSplit.call(user: reader, organisation: org),
             described_class.without(Notification.inbox_unread(reader, org), organisation_ids: ids).count]
          end
        end

        expect(split.notifications).to eq(listed)
        expect(split.total).to eq(2)
      end
    end
  end
end
