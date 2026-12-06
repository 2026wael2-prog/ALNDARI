import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import Modal from './Modal';

describe('Modal Component', () => {
  it('calls onClose when the close (X) button is clicked even if closeOnBackdropClick is false', () => {
    const handleClose = vi.fn();
    render(
      <Modal
        isOpen={true}
        onClose={handleClose}
        title="نافذة تجريبية"
        closeOnBackdropClick={false}
      >
        <div>محتوى النافذة</div>
      </Modal>
    );

    const closeBtn = screen.getByLabelText('إغلاق النافذة');
    expect(closeBtn).toBeDefined();

    fireEvent.click(closeBtn);
    expect(handleClose).toHaveBeenCalledTimes(1);
  });

  it('does not call onClose when clicking backdrop if closeOnBackdropClick is false', () => {
    const handleClose = vi.fn();
    render(
      <Modal
        isOpen={true}
        onClose={handleClose}
        title="نافذة تجريبية"
        closeOnBackdropClick={false}
      >
        <div>محتوى النافذة</div>
      </Modal>
    );

    // The overlay is the first element created in document.body
    const backdrop = document.body.querySelector('.fixed.inset-0');
    expect(backdrop).not.toBeNull();

    if (backdrop) {
      fireEvent.click(backdrop);
    }
    expect(handleClose).not.toHaveBeenCalled();
  });

  it('calls onClose when clicking backdrop if closeOnBackdropClick is true', () => {
    const handleClose = vi.fn();
    render(
      <Modal
        isOpen={true}
        onClose={handleClose}
        title="نافذة تجريبية"
        closeOnBackdropClick={true}
      >
        <div>محتوى النافذة</div>
      </Modal>
    );

    const backdrop = document.body.querySelector('.fixed.inset-0');
    expect(backdrop).not.toBeNull();

    if (backdrop) {
      fireEvent.click(backdrop);
    }
    expect(handleClose).toHaveBeenCalledTimes(1);
  });

  it('sets data-theme-scope="app" on the portal root element', () => {
    render(
      <Modal isOpen={true} onClose={vi.fn()} title="نطاق الثيم">
        <div>محتوى</div>
      </Modal>
    );

    const portalRoot = document.body.querySelector('[data-theme-scope="app"]');
    expect(portalRoot).not.toBeNull();
  });

  it('restores parent modal Escape key handling after nested child modal closes', () => {
    const closeParent = vi.fn();
    const closeChild = vi.fn();

    const { rerender } = render(
      <>
        <Modal isOpen={true} onClose={closeParent} title="النافذة الأم">
          <div>محتوى الأم</div>
        </Modal>
        <Modal isOpen={true} onClose={closeChild} title="النافذة الفرعية">
          <div>محتوى الفرعية</div>
        </Modal>
      </>
    );

    // Escape while child is open closes ONLY the topmost child modal
    fireEvent.keyDown(document, { key: 'Escape' });
    expect(closeChild).toHaveBeenCalledTimes(1);
    expect(closeParent).not.toHaveBeenCalled();

    // Rerender with child closed; Escape must now close the parent modal
    rerender(
      <>
        <Modal isOpen={true} onClose={closeParent} title="النافذة الأم">
          <div>محتوى الأم</div>
        </Modal>
        <Modal isOpen={false} onClose={closeChild} title="النافذة الفرعية">
          <div>محتوى الفرعية</div>
        </Modal>
      </>
    );

    fireEvent.keyDown(document, { key: 'Escape' });
    expect(closeParent).toHaveBeenCalledTimes(1);
  });
});
